import 'dart:async';
import 'dart:io' as io;

import 'package:clash_service/clash_service.dart';
import 'package:common/common.dart';
import 'package:dio/dio.dart';
import 'package:file/file.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_nop/flutter_nop.dart';
import 'package:nop/nop.dart';

import '../pages/home/widget/dashboard/ip_addr.dart';

final class ClashEvent extends ProviderBase {
  new();
  static final provider = PageInstanceCreator<ClashEvent>.shared(
    () => ClashEvent(),
  );

  String get appConfigPath => G.appConfigPath;
  String get unixSocketPath => G.unixSocketPath;

  final ClashApi clashApi = .new(
    appConfigPath: G.appConfigPath,
    unixSocketPath: G.unixSocketPath,
  );

  final _mixedPort = SettingsHive.mixedPort.val;
  final _allowLan = SettingsHive.allowLan.val;
  final _ipv6 = SettingsHive.ipv6.val;
  final _logLevel = SettingsHive.logLevel.val;
  final _tunStack = SettingsHive.tunStack.val;
  final _mode = SettingsHive.mode.val;

  /// Self-held listener ref: any settings change is coalesced into one [scheduleApply].
  late final _settingsRef = Ref(onChanged: scheduleApply);

  /// All 5 settings [Ref] to the same ref, matching the old combined listener style and order.
  void _holdSettings(Ref ref) {
    _mixedPort.watchRef(ref);
    _allowLan.watchRef(ref);
    _ipv6.watchRef(ref);
    _logLevel.watchRef(ref);
    _tunStack.watchRef(ref);
    _mode.watchRef(ref);
  }

  void updateMode(SettingMode mode) {
    if (SettingsHive.mode.value == mode) return;
    SettingsHive.mode.value = mode;
    // Mode should take effect as soon as it is tapped, so it is excluded from the coalescing window.
    unawaited(applyConfig(immediate: true));
  }

  Timer? _refreshIp;

  AppLifecycleListener? _applifecle;

  @override
  void onInit() {
    _holdSettings(_settingsRef);
    _createTimer();
    _applifecle = .new(
      onHide: () {
        _refreshIp?.cancel();
        _refreshIp = null;
      },
      onResume: () {
        _createTimer();
      },
    );
    super.onInit();
  }

  void _createTimer() {
    _refreshIp?.cancel();
    _refreshIp = Timer.periodic(
      const Duration(minutes: 5),
      (t) => ipInfo.refresh(),
    );
  }

  @override
  void onDispose() {
    _settingsRef.dispose();
    _applyTimer?.cancel();
    _applyTimer = null;
    _applifecle?.dispose();
    _applifecle = null;
    _refreshIp?.cancel();
    _refreshIp = null;
    super.onDispose();
  }

  Future<void> closeConnection(String id) => clashApi.closeConnection(id);

  Future<void> updateConfig(Profile profile) async {
    try {
      await syncConfigDotYaml(profile);
      await applyConfig(immediate: true);
    } catch (e) {
      Log.i(e);
    }
  }

  late final ipInfo = NotifierRefAsync<IPInfo>(((Ref ref) async {
    _holdSettings(ref);
    final running = await wrap(ClashService.isProxyActive) ?? false;
    return await IpAddr.getIpInfo(viaProxy: running);
  }), retryDuration: const Duration(seconds: 10));

  Future<ClashProfile> currentClashProfile() => _currentProfile.valueAsync;

  Future<String> _initConfig() =>
      initConfigPath((profile) => reloadConfigs(profile));

  late final _currentProfile = ((Ref ref) async {
    final path = await _initConfig();
    return BaseConfig.currentProfileData.watchRef(ref).toClashProfile(path);
  }).val;

  /// Settings changed: coalesce rapid edits within [applyDelay], then run [applyConfig] once.
  ///
  /// Each call resets the timer, so the last edit always reaches the core (the old version
  /// used `if (timer.isActive) return` and dropped subsequent edits).
  void scheduleApply() {
    _applyTimer?.cancel();
    _applyTimer = Timer(
      applyDelay,
      () => unawaited(applyConfig(immediate: true)),
    );
  }

  static const applyDelay = Duration(milliseconds: 400);

  Timer? _applyTimer;
  Future<void>? _applying;
  bool _applyAgain = false;

  /// Applies the app settings to config.yaml and makes the running core rebuild from it.
  ///
  /// All platform differences are contained here; callers just say 'config changed':
  /// - Desktop: hand the mode to the service, then reload in place;
  /// - Android: write config.yaml first (the sole source of truth after a mobile restart); while TUN is up it can only
  ///   hot-reload (a rebuild tears down TUN too), otherwise rebuild through the VPN service;
  /// - iOS: let the core read config.yaml directly.
  ///
  /// Only one round runs at a time: requests arriving during a run trigger one follow-up run with the latest settings, so files are never
  /// written concurrently and no change is lost.
  Future<void> applyConfig({bool immediate = false}) {
    if (!immediate) {
      scheduleApply();
      return _applying ?? Future<void>.value();
    }

    _applyTimer?.cancel();
    if (_applying case var running?) {
      // This round still uses the old settings; run once more with the latest values after it finishes.
      _applyAgain = true;
      return running;
    }

    final future = _applying = _applyOnce();
    return future.whenComplete(() {
      _applying = null;
      if (_applyAgain) {
        _applyAgain = false;
        unawaited(applyConfig(immediate: true));
      }
    });
  }

  Future<void> _applyOnce() async {
    try {
      final profile = await currentClashProfile();
      await _writeSettings();
      await _reloadEngine(profile);
      proxyData.refresh();
    } catch (e) {
      Log.e('apply Clash config failed: $e');
    }
  }

  late final proxyData = NotifierRefAsyncScope(
    (Ref ref) => clashApi.getProxies(),
  );

  /// Writes the settings into config.yaml. The mobile service reads only this file: kernel restarts and cold starts use
  /// it, and without writing it, changed settings only live in this round's memory.
  Future<void> _writeSettings() async {
    if (!io.Platform.isAndroid && !io.Platform.isIOS) return;
    await syncConfigDotYaml(BaseConfig.currentProfileData.value);
  }

  Future<void> _reloadEngine(ClashProfile profile) async {
    if (io.Platform.isMacOS || io.Platform.isLinux || io.Platform.isWindows) {
      // Hand the app's current mode to the service first: it remembers the value and corrects the old mode in
      // config.yaml after reloading; otherwise the service's stale value would override the mode changed in the app.
      await ClashService.setMode(SettingsHive.mode.value.name);
      final response = await ClashService.reloadClashConfig();
      if (!response.success) {
        Log.e('reload Clash config failed: ${response.data}');
        return;
      }
      Log.i(response.data);
      return;
    }

    // The mobile core is also behind cs.sock; switch the mode in place first so users do not wait for the reload.
    await ClashService.setMode(SettingsHive.mode.value.name);

    if (io.Platform.isAndroid) {
      // While TUN is up only a hot reload is possible: going through VpnService again tears down TUN and users see the VPN
      // disconnect. Port and rule changes are still loaded by mihomo itself.
      if (await ClashService.isVpnActive()) {
        await clashApi.updateConfigPath(configYaml.path);
        return;
      }
      final accepted = await ClashService.reloadCoreConfig(
        profile,
        controllerSocketPath: unixSocketPath,
      );
      if (!accepted) {
        Log.e('failed to request Android core configuration reload');
      }
      return;
    }

    await clashApi.updateConfigPath(configYaml.path);
  }

  File getFile(String url) {
    return G.getCacheFile(url);
  }

  final dlConfigDio = Dio();

  /// The freshest copy of [profile] known to the store.
  ///
  /// Queued refreshes may have been started with a profile that has since been
  /// updated (or just downloaded by another tick), so the queued task re-reads
  /// it instead of trusting the captured snapshot.
  Profile _latestProfile(Profile profile) {
    final id = profile.id;
    if (id == null) return profile;
    return BaseConfig.profiles.value[id] ?? profile;
  }

  Future<bool> reloadConfigs(Profile profile, {bool refresh = false}) async {
    if (profile.url == null) return false;

    final res = await EventQueue.run(profile.id, () async {
      profile = _latestProfile(profile);
      final url = profile.url;
      if (url == null) return false;

      var file = getFile(url);

      final fileExists = await file.exists();
      if (!fileExists || profile.shouldUpdate() || refresh) {
        try {
          Log.w('update: $url');

          final responseFile = await dlConfigDio.get<String>(
            url,
            options: .new(
              responseType: ResponseType.plain,
              headers: {'User-Agent': 'clash/mihomo'},
            ),
          );
          final fileData = responseFile.data;
          final info =
              responseFile.headers['subscription-userinfo']?.firstOrNull ?? '';

          final disposition = responseFile.headers['content-disposition'];

          final fileName = _getFilenameFromContentDisposition(
            disposition?.join(''),
          );
          final userInfo = _parseSubscriptionUserInfo(info);

          final baseName = file.path;

          if (fileData != null && fileData.isNotEmpty) {
            final fileTemp = file.parent.childFile('$baseName.temp');
            if (!await fileTemp.exists()) {
              await fileTemp.create(recursive: true);
            }

            await fileTemp.writeAsString(fileData, flush: true);
            if (!await file.exists()) {
              await file.create(recursive: true);
            }
            await fileTemp.rename(file.path);
          }

          profile = profile.copyWith(
            rawName: fileName,
            upload: userInfo['upload'],
            download: userInfo['download'],
            total: userInfo['total'],
            expire: userInfo['expire'],
            updateTime: DateTime.now(),
            name: profile.name,
            updateInterval: profile.updateInterval,
            url: profile.url,
            scriptId: profile.scriptId,
          );
        } catch (e, s) {
          Log.e('$e,$s');
          profile = profile.copyWith(
            isError: true,
            updateTime: DateTime.now(),
            name: profile.name,
            updateInterval: profile.updateInterval,
            url: profile.url,
            scriptId: profile.scriptId,
          );
        }
      }

      if (profile.id case var id?
          when BaseConfig.profiles.val.aMap.containsKey(id)) {
        BaseConfig.profiles.val.aMap[id] = profile;
      }
      return true;
    });

    return res;
  }
}

String? _getFilenameFromContentDisposition(String? header) {
  if (header == null || header.isEmpty) return null;

  // 1) Prefer parsing RFC 5987 filename*=charset'lang'encoded
  final starMatch = RegExp(
    r"filename\*\s*=\s*([^']*)'[^']*'([^;]+)",
    caseSensitive: false,
  ).firstMatch(header);

  if (starMatch != null) {
    final charset = (starMatch.group(1) ?? 'UTF-8').toUpperCase();
    final encoded = starMatch.group(2)!.trim();
    try {
      if (charset == 'ISO-8859-1') {
        // Decode %XX bytes one by one, then restore via latin1
        final bytes = <int>[];
        for (var i = 0; i < encoded.length; i++) {
          if (encoded[i] == '%' && i + 2 < encoded.length) {
            bytes.add(int.parse(encoded.substring(i + 1, i + 3), radix: 16));
            i += 2;
          } else {
            bytes.add(encoded.codeUnitAt(i));
          }
        }
        return String.fromCharCodes(bytes);
      }
      return Uri.decodeComponent(encoded); // UTF-8
    } catch (_) {
      // On decode failure keep trying the plain filename
    }
  }

  // 2) Plain filename=, supporting quoted (with escaped \") and unquoted forms
  final match = RegExp(
    r'''filename\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^;]+))''',
    caseSensitive: false,
  ).firstMatch(header);

  if (match != null) {
    final quoted = match.group(1);
    if (quoted != null) {
      // Restore escapes like \" and \\
      return quoted.replaceAllMapped(RegExp(r'\\(.)'), (m) => m.group(1)!);
    }
    final unquoted = match.group(2)?.trim();
    if (unquoted != null && unquoted.isNotEmpty) return unquoted;
  }

  return null;
}

Map<String, int> _parseSubscriptionUserInfo(String info) {
  final values = <String, int>{};
  for (final part in info.split(';')) {
    final separator = part.indexOf('=');
    if (separator < 0) continue;

    final key = part.substring(0, separator).trim().toLowerCase();
    if (key != 'upload' &&
        key != 'download' &&
        key != 'total' &&
        key != 'expire') {
      continue;
    }

    final value = int.tryParse(part.substring(separator + 1).trim());
    if (value != null) values[key] = value;
  }
  return values;
}

extension ProfileServiceX on Profile {
  /// Builds the service payload for this profile.
  ClashProfile toClashProfile(String configDir) {
    return ClashProfile(
      configDir: configDir,
      id: id,
      name: showName,
      url: url,
      updateInterval: updateInterval,
      updateTime: updateTime,
      script: SettingsHive.getScript(scriptId)?.script,
    );
  }
}
