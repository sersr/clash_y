import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:path/path.dart' as p;

const fs = LocalFileSystem();

const _desktopPlatforms = {'windows', 'macos', 'linux'};
const _allPlatforms = {..._desktopPlatforms, 'android', 'aab', 'all'};

/// Builds a release package for one platform and copies the artifact to dist/.
///
/// The platform argument matches `flutter build`: windows, macos, linux,
/// android (APK), aab (App Bundle), or all (the host desktop platform plus
/// Android).
Future<void> main(List<String> args) async {
  final options = _parseArgs(args);
  if (options == null) {
    _usage();
    exit(64);
  }
  if (options.showHelp) {
    _usage();
    return;
  }

  final root = _repositoryRoot();
  final pubspec = root.childFile('pubspec.yaml');
  final originalPubspec = pubspec.readAsStringSync();
  final configuredVariant = _readVariant(originalPubspec);
  final variant = options.variant ?? configuredVariant;
  final version = _readVersion(originalPubspec);

  final platforms = options.platform == 'all'
      ? _hostBuildablePlatforms()
      : [options.platform];
  for (final platform in platforms) {
    if (!_canBuildOnHost(platform)) {
      stderr.writeln(
        '[package] $platform cannot be built on ${Platform.operatingSystem}',
      );
      exit(1);
    }
  }

  final switchedVariant =
      options.variant != null && options.variant != configuredVariant;
  if (switchedVariant) {
    pubspec.writeAsStringSync(
      _replaceVariant(originalPubspec, options.variant!),
      flush: true,
    );
    stdout.writeln(
      '[package] variant: $configuredVariant -> ${options.variant}',
    );
  }

  try {
    for (final platform in platforms) {
      stdout.writeln('[package] building $platform ($variant)...');
      final exit = await _runFlutterBuild(root, platform, options);
      if (exit != 0) {
        stderr.writeln('[package] flutter build $platform failed ($exit)');
        exitCode = exit;
        return;
      }
      if (!options.package) continue;
      final artifacts = await _collectArtifacts(
        root,
        platform,
        version: version,
        variant: variant,
        split: options.split,
      );
      for (final artifact in artifacts) {
        stdout.writeln(
          '[package] ${p.relative(artifact.path, from: root.path)} '
          '(${_human(artifact.lengthSync())})',
        );
      }
    }
  } finally {
    if (switchedVariant) {
      pubspec.writeAsStringSync(originalPubspec, flush: true);
      stdout.writeln('[package] restored pubspec variant: $configuredVariant');
    }
  }
}

final class _Options {
  _Options({
    required this.platform,
    this.variant,
    this.split = false,
    this.obfuscate = true,
    this.package = true,
    this.showHelp = false,
  });

  final String platform;
  final String? variant;
  final bool split;
  final bool obfuscate;
  final bool package;
  final bool showHelp;
}

_Options? _parseArgs(List<String> args) {
  if (args.isEmpty) return _Options(platform: '', showHelp: true);
  if (args.contains('-h') || args.contains('--help')) {
    return _Options(platform: '', showHelp: true);
  }

  String? platform;
  String? variant;
  var split = false;
  var obfuscate = true;
  var package = true;

  for (var index = 0; index < args.length; index++) {
    final arg = args[index];
    switch (arg) {
      case '--split':
        split = true;
      case '--no-obfuscate':
        obfuscate = false;
      case '--no-package':
        package = false;
      case '--variant':
        if (index + 1 >= args.length) return null;
        variant = args[++index];
        if (variant != 'lite' && variant != 'full') return null;
      default:
        if (arg.startsWith('-') || platform != null) return null;
        if (!_allPlatforms.contains(arg)) return null;
        platform = arg;
    }
  }
  if (platform == null) return null;
  return _Options(
    platform: platform,
    variant: variant,
    split: split,
    obfuscate: obfuscate,
    package: package,
  );
}

void _usage() {
  stdout.writeln('''
Usage: dart run tools/bin/package.dart <platform> [options]

Platforms:
  windows   Build a Windows release and zip it
  macos     Build a macOS release and zip clashy.app
  linux     Build a Linux release and tar.gz the bundle
  android   Build a release APK (arm64-v8a)
  aab       Build a release Android App Bundle
  all       Android + the desktop platform of this host

Options:
  --variant lite|full   clashy_service binary variant (default: root pubspec)
  --split               Android: build per-ABI APKs (--split-per-abi)
  --no-obfuscate        Skip --obfuscate --split-debug-info
  --no-package          Only run flutter build; do not archive into dist/
  -h, --help            Show this help

Artifacts are written to dist/.
''');
}

/// Resolves the repository root so the script also works from `tools/`.
Directory _repositoryRoot() {
  var dir = fs.currentDirectory;
  while (dir.path != dir.parent.path) {
    if (dir.childDirectory('packages').existsSync() &&
        dir.childDirectory('lib').existsSync()) {
      return dir;
    }
    dir = dir.parent;
  }
  return fs.currentDirectory;
}

String _readVersion(String pubspec) {
  for (final line in const LineSplitter().convert(pubspec)) {
    final trimmed = line.trim();
    if (trimmed.startsWith('version:')) {
      return trimmed.substring('version:'.length).split('#').first.trim();
    }
  }
  throw StateError('version not found in pubspec.yaml');
}

String _readVariant(String pubspec) {
  var inService = false;
  var serviceIndent = 0;
  for (final line in const LineSplitter().convert(pubspec)) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
    final indent = line.length - line.trimLeft().length;
    if (trimmed == 'clash_service:') {
      inService = true;
      serviceIndent = indent;
      continue;
    }
    if (!inService) continue;
    if (indent <= serviceIndent) {
      inService = false;
      continue;
    }
    if (trimmed.startsWith('variant:')) {
      final value = trimmed
          .substring('variant:'.length)
          .split('#')
          .first
          .trim();
      if (value == 'lite' || value == 'full') return value;
    }
  }
  return 'lite';
}

String _replaceVariant(String pubspec, String variant) {
  final trailingNewline = pubspec.endsWith('\n');
  final lines = const LineSplitter().convert(pubspec);
  var inService = false;
  var serviceIndent = 0;
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
    final indent = line.length - line.trimLeft().length;
    if (trimmed == 'clash_service:') {
      inService = true;
      serviceIndent = indent;
      continue;
    }
    if (!inService) continue;
    if (indent <= serviceIndent) {
      inService = false;
      continue;
    }
    if (trimmed.startsWith('variant:')) {
      final prefix = line.substring(0, indent);
      lines[index] =
          '$prefix'
          'variant: $variant';
      return '${lines.join('\n')}${trailingNewline ? '\n' : ''}';
    }
  }
  throw StateError(
    'variant not found under hooks.user_defines.clash_service in pubspec.yaml',
  );
}

List<String> _hostBuildablePlatforms() {
  final desktop = switch (Platform.operatingSystem) {
    'windows' => 'windows',
    'macos' => 'macos',
    'linux' => 'linux',
    _ => null,
  };
  return [?desktop, 'android'];
}

bool _canBuildOnHost(String platform) {
  return switch (platform) {
    'windows' => Platform.isWindows,
    'macos' => Platform.isMacOS,
    'linux' => Platform.isLinux,
    'android' || 'aab' => true,
    _ => false,
  };
}

Future<int> _runFlutterBuild(
  Directory root,
  String platform,
  _Options options,
) async {
  final args = switch (platform) {
    'windows' => ['build', 'windows', '--release'],
    'macos' => ['build', 'macos', '--release'],
    'linux' => ['build', 'linux', '--release'],
    'android' => [
      'build',
      'apk',
      '--release',
      if (options.split) '--split-per-abi',
    ],
    'aab' => ['build', 'appbundle', '--release'],
    _ => throw UnsupportedError('unsupported platform: $platform'),
  };
  if (options.obfuscate) {
    final symbols = p.join('build', 'symbols', platform);
    args.addAll(['--obfuscate', '--split-debug-info=$symbols']);
  }
  return _run('flutter', args, root);
}

Future<List<File>> _collectArtifacts(
  Directory root,
  String platform, {
  required String version,
  required String variant,
  required bool split,
}) async {
  final dist = root.childDirectory('dist')..createSync(recursive: true);
  final prefix = 'clashy-$version-$variant';

  switch (platform) {
    case 'android':
      final apkDir = root.childDirectory('build/app/outputs/flutter-apk');
      final sources = split
          ? apkDir
                .listSync()
                .whereType<File>()
                .where(
                  (file) =>
                      file.basename.startsWith('app-') &&
                      file.basename.endsWith('-release.apk'),
                )
                .toList()
          : [apkDir.childFile('app-release.apk')];
      if (sources.isEmpty) {
        throw StateError('no APK produced in ${apkDir.path}');
      }
      final artifacts = <File>[];
      for (final source in sources) {
        if (!source.existsSync()) {
          throw StateError('APK not found: ${source.path}');
        }
        final abi = split
            ? source.basename
                  .replaceFirst('app-', '')
                  .replaceFirst('-release.apk', '')
            : '';
        final suffix = abi.isEmpty ? '' : '-$abi';
        final target = dist.childFile('$prefix-android$suffix.apk');
        source.copySync(target.path);
        artifacts.add(target);
      }
      return artifacts;

    case 'aab':
      final source = root.childFile(
        'build/app/outputs/bundle/release/app-release.aab',
      );
      if (!source.existsSync())
        throw StateError('AAB not found: ${source.path}');
      final target = dist.childFile('$prefix-android.aab');
      source.copySync(target.path);
      return [target];

    case 'windows':
      final source = root.childDirectory('build/windows/x64/runner/Release');
      if (!source.existsSync()) {
        throw StateError('Windows build not found: ${source.path}');
      }
      final target = dist.childFile('$prefix-windows-x64.zip');
      if (target.existsSync()) target.deleteSync();
      final script =
          "Compress-Archive -Path '${p.join(source.path, '*')}' "
          "-DestinationPath '${target.path}' -Force";
      final exit = await _run('powershell', [
        '-NoProfile',
        '-Command',
        script,
      ], root);
      if (exit != 0) throw StateError('compress Windows build failed');
      return [target];

    case 'macos':
      final source = root.childDirectory(
        'build/macos/Build/Products/Release/clashy.app',
      );
      if (!source.existsSync()) {
        throw StateError('macOS build not found: ${source.path}');
      }
      final target = dist.childFile('$prefix-macos.zip');
      if (target.existsSync()) target.deleteSync();
      final exit = await _run('ditto', [
        '-c',
        '-k',
        '--keepParent',
        source.path,
        target.path,
      ], root);
      if (exit != 0) throw StateError('zip macOS build failed');
      return [target];

    case 'linux':
      final source = root.childDirectory('build/linux/x64/release/bundle');
      if (!source.existsSync()) {
        throw StateError('Linux build not found: ${source.path}');
      }
      final target = dist.childFile('$prefix-linux-x64.tar.gz');
      if (target.existsSync()) target.deleteSync();
      final exit = await _run('tar', [
        '-czf',
        target.path,
        '-C',
        source.path,
        '.',
      ], root);
      if (exit != 0) throw StateError('archive Linux build failed');
      return [target];
  }
  throw UnsupportedError('unsupported platform: $platform');
}

Future<int> _run(String executable, List<String> args, Directory root) async {
  final process = await Process.start(
    executable,
    args,
    workingDirectory: root.path,
    runInShell: Platform.isWindows,
    mode: ProcessStartMode.inheritStdio,
  );
  return process.exitCode;
}

String _human(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(value >= 100 || unit == 0 ? 0 : 1)}${units[unit]}';
}
