import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:simple_secure_storage/simple_secure_storage.dart';
import 'package:webdav_client_plus/webdav_client_plus.dart';

import 'global.dart';
import 'hive.dart';

const _passwordKey = 'webdav.backup.password';
const _secureStorageOptions = InitializationOptions(
  appName: 'Clashy',
  namespace: 'clashy',
);
const _remoteArchiveName = 'clashy-backup.zip';
const _manifestName = 'hive/.clashy-backup.json';
const _hiveSnapshotName = 'hive/.clashy-hives.json';

class WebDavBackupSettings {
  const WebDavBackupSettings({
    this.url = '',
    this.username = '',
    this.remotePath = '/clashy-backup',
    this.autoSync = false,
  });

  final String url;
  final String username;
  final String remotePath;
  final bool autoSync;

  factory WebDavBackupSettings.fromJson(Map<String, dynamic> json) {
    return WebDavBackupSettings(
      url: json['url'] as String? ?? '',
      username: json['username'] as String? ?? '',
      remotePath: json['remotePath'] as String? ?? '/clashy-backup',
      autoSync: json['autoSync'] as bool? ?? false,
    );
  }

  Map<String, Object> toJson() => {
    'url': url,
    'username': username,
    'remotePath': remotePath,
    'autoSync': autoSync,
  };
}

class WebDavSyncResult {
  const WebDavSyncResult({required this.message, this.restored = false});

  final String message;
  final bool restored;
}

class WebDavBackupService {
  static Future<void>? _secureStorageInitialization;

  Iterable<Hives> get _backupHives => Hives.values.where(
    (hive) => hive != Hives.webdav && hive != Hives.window,
  );

  WebDavBackupSettings loadSettings() => WebDavHive.settings.value;

  Future<void> saveSettings(
    WebDavBackupSettings settings, {
    required String password,
  }) async {
    final remotePath = _normalizeRemotePath(settings.remotePath);
    if (settings.url.trim().isNotEmpty) {
      _validatedUri(settings.url, settings.username, password);
    }

    if (password.isNotEmpty) {
      await _writePassword(password);
    } else if (settings.username.trim().isEmpty) {
      await _writePassword('');
    }

    final normalized = WebDavBackupSettings(
      url: settings.url.trim().replaceFirst(RegExp(r'/+$'), ''),
      username: settings.username.trim(),
      remotePath: remotePath,
      autoSync: settings.autoSync,
    );
    WebDavHive.settings.value = normalized;
  }

  Future<void> testConnection() async {
    final settings = loadSettings();
    final client = await _clientFor(settings);
    await client.ping();
    await client.mkdirAll(settings.remotePath);
    await client.readDir(settings.remotePath);
  }

  Future<File> exportArchive(String destinationPath) async {
    final destination = File(destinationPath);
    await destination.parent.create(recursive: true);
    await _writeSnapshot(destination);
    return destination;
  }

  Future<void> restoreArchive(String archivePath) async {
    final archiveFile = File(archivePath);
    if (!await archiveFile.exists()) {
      throw StateError('The selected ZIP backup does not exist.');
    }

    final decoded = await _decodeSnapshot(archiveFile);
    try {
      await _restoreSnapshot(decoded.archive, modifiedAt: decoded.modifiedAt);
    } finally {
      await decoded.input.close();
    }
  }

  Future<WebDavSyncResult> synchronize() async {
    final settings = loadSettings();
    final client = await _clientFor(settings);
    await client.mkdirAll(settings.remotePath);

    final temporaryDirectory = await Directory.systemTemp.createTemp(
      'clashy-webdav-',
    );
    final localArchive = File(p.join(temporaryDirectory.path, 'local.zip'));
    final remoteArchive = File(p.join(temporaryDirectory.path, 'remote.zip'));

    try {
      final localSnapshot = await _writeSnapshot(localArchive);
      final remotePath = _remoteArchivePath(settings.remotePath);
      if (!await client.exists(remotePath)) {
        await client.writeFile(localArchive.path, remotePath);
        return const WebDavSyncResult(message: 'Uploaded local backup.');
      }

      await client.readFile(remotePath, remoteArchive.path);
      final decodedRemote = await _decodeSnapshot(remoteArchive);
      try {
        if (!localSnapshot.hasLocalData) {
          await _restoreSnapshot(
            decodedRemote.archive,
            modifiedAt: decodedRemote.modifiedAt,
          );
          return const WebDavSyncResult(
            message: 'Restored remote backup on first sync.',
            restored: true,
          );
        }

        // Do nothing if the content is the same. Byte hashes include timestamps, so they never match across devices.
        if (localSnapshot.sha256 == decodedRemote.sha256 ||
            localSnapshot.contentSha256 == decodedRemote.contentSha256) {
          return const WebDavSyncResult(
            message: 'Backups are already in sync.',
          );
        }

        if (decodedRemote.modifiedAt.isAfter(localSnapshot.modifiedAt)) {
          await _restoreSnapshot(
            decodedRemote.archive,
            modifiedAt: decodedRemote.modifiedAt,
          );
          return const WebDavSyncResult(
            message: 'Restored newer remote backup.',
            restored: true,
          );
        }
        await client.writeFile(localArchive.path, remotePath);
        return const WebDavSyncResult(message: 'Uploaded newer local backup.');
      } finally {
        await decodedRemote.input.close();
      }
    } finally {
      await temporaryDirectory.delete(recursive: true);
    }
  }

  Future<WebdavClient> _clientFor(WebDavBackupSettings settings) async {
    final uri = _validatedUri(settings.url, settings.username, null);
    final password = await _readPassword();
    final username = settings.username.trim();
    if (username.isNotEmpty && (password == null || password.isEmpty)) {
      throw StateError('Enter the WebDAV password before connecting.');
    }
    if (username.isEmpty && password != null && password.isNotEmpty) {
      throw StateError('A WebDAV username is required when using a password.');
    }

    return username.isEmpty
        ? WebdavClient.noAuth(url: uri.toString())
        : WebdavClient.basicAuth(
            url: uri.toString(),
            user: username,
            pwd: password!,
          );
  }

  Uri _validatedUri(String value, String username, String? password) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        !const {'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const FormatException(
        'Enter a valid WebDAV URL without embedded credentials or query parameters.',
      );
    }

    // if ((username.trim().isNotEmpty || (password?.isNotEmpty ?? false)) &&
    //     uri.scheme.toLowerCase() != 'https') {
    //   throw const FormatException(
    //     'WebDAV authentication requires an HTTPS URL.',
    //   );
    // }

    return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
  }

  String _normalizeRemotePath(String value) {
    final path = value.trim();
    if (path.contains(r'\') || path.contains('?') || path.contains('#')) {
      throw const FormatException('Enter a valid WebDAV folder path.');
    }
    final segments = path.split('/').where((part) => part.isNotEmpty).toList();
    if (segments.any((part) => part == '.' || part == '..')) {
      throw const FormatException(
        'The WebDAV folder path cannot contain "." or "..".',
      );
    }
    return '/${segments.join('/')}';
  }

  /// macOS builds are currently ad-hoc signed without entitlements, so keychain-access-groups is unavailable and
  /// data-protection keychain access always returns -34018; the password lives with settings in the local webdav box.
  bool get _localPasswordStore => Platform.isMacOS;

  Future<String?> _readPassword() async {
    if (_localPasswordStore) {
      final password = WebDavHive.password.value;
      return password.isEmpty ? null : password;
    }
    await _ensureSecureStorage();
    return SimpleSecureStorage.read(_passwordKey);
  }

  Future<void> _writePassword(String password) async {
    if (_localPasswordStore) {
      WebDavHive.password.value = password;
      return;
    }
    await _ensureSecureStorage();
    if (password.isEmpty) {
      await SimpleSecureStorage.delete(_passwordKey);
    } else {
      await SimpleSecureStorage.write(_passwordKey, password);
    }
  }

  Future<void> _ensureSecureStorage() {
    final initialization = _secureStorageInitialization;
    if (initialization != null) return initialization;

    final future = SimpleSecureStorage.initialize(_secureStorageOptions);
    _secureStorageInitialization = future;
    return future.catchError((Object error, StackTrace stackTrace) {
      _secureStorageInitialization = null;
      Error.throwWithStackTrace(error, stackTrace);
    });
  }

  String _remoteArchivePath(String remotePath) {
    final base = remotePath == '/' ? '' : remotePath;
    return '$base/$_remoteArchiveName';
  }

  /// Profile fields included in the backup.
  static const _profileBackupKeys = [
    'id',
    'name',
    'updateInterval',
    'url',
    'scriptId',
  ];

  /// Keep only the subscription itself in backups; quotas and update times are written by each machine itself.
  static String _slimProfiles(String data) {
    final decoded = jsonDecode(data);
    if (decoded is! Map) return data;

    return jsonEncode({
      for (final entry in decoded.entries)
        if (entry.value is Map)
          entry.key as String: {
            for (final key in _profileBackupKeys)
              key: (entry.value as Map)[key],
          }
        else
          entry.key as String: entry.value,
    });
  }

  /// Use fields from the backup as-is; keep local values for fields not backed up.
  static String _mergeProfiles(String? localData, String backupData) {
    final backup = jsonDecode(backupData);
    if (backup is! Map) return backupData;

    final local = localData == null ? null : jsonDecode(localData);
    if (local is! Map) return backupData;

    final result = <String, dynamic>{};
    for (final entry in backup.entries) {
      final id = entry.key as String;
      final remoteProfile = entry.value;
      final localProfile = local[id];
      if (remoteProfile is! Map || localProfile is! Map) {
        result[id] = remoteProfile;
        continue;
      }
      result[id] = {
        for (final key in _profileBackupKeys) key: remoteProfile[key],
        for (final entry in localProfile.entries)
          if (!_profileBackupKeys.contains(entry.key)) entry.key: entry.value,
      };
    }
    return jsonEncode(result);
  }

  Future<_LocalSnapshot> _writeSnapshot(File outputFile) async {
    await outputFile.parent.create(recursive: true);
    await Future.wait(_backupHives.map((hive) => hive.box.flush()));

    final hiveData = <String, Object?>{};
    var hasLocalData = false;
    for (final hive in _backupHives) {
      final values = SplayTreeMap<String, dynamic>();
      for (final key in hive.box.keys) {
        final keyName = key.toString();
        final value = hive.box.get(key);
        values[keyName] =
            hive == Hives.config &&
                keyName == BaseConfig.profiles.name &&
                value is String
            ? _slimProfiles(value)
            : value;
      }
      if (values.isNotEmpty) hasLocalData = true;
      hiveData[hive.name] = values;
    }

    final archive = Archive();
    var latestModified = DateTime.fromMillisecondsSinceEpoch(0);

    final hiveDirectory = Directory(p.join(G.appSubPath, 'hives'));
    for (final hive in _backupHives) {
      final source = File(p.join(hiveDirectory.path, '${hive.name}.hive'));
      if (!await source.exists()) continue;
      final stat = await source.stat();
      if (stat.modified.isAfter(latestModified)) {
        latestModified = stat.modified;
      }
    }

    final hiveJson = jsonEncode(hiveData);
    final hiveSnapshot = ArchiveFile.string(_hiveSnapshotName, hiveJson)
      ..lastModTime = latestModified.millisecondsSinceEpoch ~/ 1000;
    archive.addFile(hiveSnapshot);

    // Timestamp-free content digest used to tell whether two devices have identical content.
    final contentDigest = sha256.convert(utf8.encode(hiveJson)).toString();
    archive.addFile(
      ArchiveFile.string(
        _manifestName,
        jsonEncode({
          'formatVersion': 1,
          'modifiedAt': latestModified.millisecondsSinceEpoch,
          'content': contentDigest,
        }),
      )..lastModTime = latestModified.millisecondsSinceEpoch ~/ 1000,
    );

    final output = OutputFileStream(outputFile.path);
    try {
      ZipEncoder(streamed: true).encodeStream(archive, output);
    } finally {
      await output.close();
      await archive.clear();
    }

    final digest = await sha256.bind(outputFile.openRead()).first;
    return _LocalSnapshot(
      latestModified,
      digest.toString(),
      contentDigest,
      hasLocalData,
    );
  }

  Future<_DecodedSnapshot> _decodeSnapshot(File file) async {
    final input = InputFileStream(file.path);
    try {
      final archive = ZipDecoder().decodeStream(
        input,
        verify: true,
        throwOnError: true,
      );
      // The backup archive only has these two files under hive; ignore other entries from older backups.
      final names = <String>{};
      for (final entry in archive.files) {
        if (entry.name != _manifestName && entry.name != _hiveSnapshotName) {
          continue;
        }
        if (entry.isSymbolicLink || entry.isHardLink) {
          throw const FormatException('Backup contains a link entry.');
        }
        if (!names.add(entry.name)) {
          throw const FormatException('Backup contains duplicate entries.');
        }
      }

      final manifest = archive.find(_manifestName);
      if (manifest == null || manifest.isDirectory || manifest.size > 65536) {
        throw const FormatException('Backup manifest is missing.');
      }
      final manifestData = Map<String, dynamic>.from(
        jsonDecode(utf8.decode(manifest.content)) as Map,
      );
      if (manifestData['formatVersion'] != 1 ||
          manifestData['modifiedAt'] is! int) {
        throw const FormatException('Backup format is not supported.');
      }

      final hiveSnapshot = archive.find(_hiveSnapshotName);
      if (hiveSnapshot == null ||
          hiveSnapshot.isDirectory ||
          hiveSnapshot.size > 16 * 1024 * 1024) {
        throw const FormatException('Hive snapshot is missing.');
      }

      final digest = (await sha256.bind(file.openRead()).first).toString();
      final modifiedAt = DateTime.fromMillisecondsSinceEpoch(
        manifestData['modifiedAt'] as int,
      );
      final content = manifestData['content'];
      return _DecodedSnapshot(
        input,
        archive,
        modifiedAt,
        digest,
        content is String ? content : null,
      );
    } catch (_) {
      input.closeSync();
      rethrow;
    }
  }

  Future<void> _restoreSnapshot(Archive archive, {DateTime? modifiedAt}) async {
    final hiveSnapshot = archive.find(_hiveSnapshotName)!;
    final hiveData = Map<String, dynamic>.from(
      jsonDecode(utf8.decode(hiveSnapshot.content)) as Map,
    );
    final supportedBoxes = _backupHives.map((hive) => hive.name).toSet();
    if (hiveData.keys.any((name) => !supportedBoxes.contains(name))) {
      throw const FormatException('Backup contains an unknown Hive box.');
    }
    final restoredBoxes = <String, Map<String, dynamic>>{};
    for (final hive in _backupHives) {
      final values = hiveData[hive.name];
      if (values != null && values is! Map) {
        throw const FormatException('Backup contains invalid Hive data.');
      }
      final boxData = Map<String, dynamic>.from(values as Map? ?? const {});
      if (boxData.values.any((value) => value is! String)) {
        throw const FormatException('Backup contains invalid Hive values.');
      }
      restoredBoxes[hive.name] = boxData;
    }

    final configBox = restoredBoxes[Hives.config.name]!;
    final backupProfiles = configBox[BaseConfig.profiles.name];
    if (backupProfiles is String) {
      final localProfiles = Hives.config.box.get(BaseConfig.profiles.name);
      configBox[BaseConfig.profiles.name] = _mergeProfiles(
        localProfiles is String ? localProfiles : null,
        backupProfiles,
      );
    }

    for (final hive in _backupHives) {
      await hive.box.clear();
      await hive.box.putAll(restoredBoxes[hive.name]!);
      await hive.box.flush();
    }
    for (final item in Hives.items) {
      item.refresh();
    }

    // Align the modification time with the backup time, otherwise this machine always counts as newer after restore
    // and every device uploads its backup again.
    if (modifiedAt != null) await _touchModifiedAt(modifiedAt);
  }

  Future<void> _touchModifiedAt(DateTime modifiedAt) async {
    await Future.wait(_backupHives.map((hive) => hive.box.flush()));

    final hiveDirectory = Directory(p.join(G.appSubPath, 'hives'));
    for (final hive in _backupHives) {
      final file = File(p.join(hiveDirectory.path, '${hive.name}.hive'));
      if (await file.exists()) await file.setLastModified(modifiedAt);
    }
  }
}

class _LocalSnapshot {
  const _LocalSnapshot(
    this.modifiedAt,
    this.sha256,
    this.contentSha256,
    this.hasLocalData,
  );

  final DateTime modifiedAt;
  final String sha256;

  /// Timestamp-free content digest.
  final String contentSha256;
  final bool hasLocalData;
}

class _DecodedSnapshot {
  const _DecodedSnapshot(
    this.input,
    this.archive,
    this.modifiedAt,
    this.sha256,
    this.contentSha256,
  );

  final InputFileStream input;
  final Archive archive;
  final DateTime modifiedAt;
  final String sha256;

  /// Older backups lack this field, so it is null.
  final String? contentSha256;
}
