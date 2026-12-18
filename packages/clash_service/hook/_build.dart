import 'dart:io' as io;

import 'package:clash_service/src/service/config.dart';
import 'package:code_assets/code_assets.dart';
import 'package:data_assets/data_assets.dart';
import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:hooks/hooks.dart';
import 'package:path/path.dart' as p;

const _fs = LocalFileSystem();

/// Builds and bundles the desktop native binaries: `bin/clashyService` (the Go
/// service, which runs with privileges on all three desktop platforms and
/// creates the TUN device itself), and on macOS `bin/clashyTray` (the menu bar
/// agent running in the user session).
///
/// Outputs are first written to [clashNativeBinDirRelativePath] (a stable
/// directory, overwritten only when its content changes), then delivered as
/// DataAssets and loaded by the app from `flutter_assets/packages/clash_service/bin/`.
Future<void> buildDesktopBinaries(
  BuildInput input,
  BuildOutputBuilder output,
) async {
  if (!input.config.buildCodeAssets) return;
  final targetOs = input.config.code.targetOS;
  if (!targetOs.isDesktop) return;

  final packageRoot = _fs.currentDirectory.childDirectory(
    input.packageRoot.toFilePath(),
  );
  final binDir = packageRoot.childDirectory(clashNativeBinDirRelativePath);
  binDir.createSync(recursive: true);

  await _buildService(input, packageRoot, binDir, targetOs, output);
  if (targetOs == .macOS) {
    await _buildTray(
      packageRoot,
      binDir,
      input.config.code.targetArchitecture,
      output,
    );
  }

  for (final item in binDir.listSync()) {
    if (item case File file) {
      output.assets.data.add(
        DataAsset(
          package: input.packageName,
          name: 'bin/${file.basename}',
          file: Uri.file(file.path, windows: targetOs == .windows),
        ),
      );
    }
  }
}

/// Go service: the main package in `packages/clash_core/core/cmd`.
Future<void> _buildService(
  BuildInput input,
  Directory packageRoot,
  Directory binDir,
  OS targetOs,
  BuildOutputBuilder output,
) async {
  final coreDir = packageRoot.parent
      .childDirectory('clash_core')
      .childDirectory('core');
  final executableName = targetOs == .windows
      ? clashWindowsServiceExecutableName
      : clashServiceExecutableName;

  await _goBuild(
    coreDir: coreDir,
    packagePath: './cmd/clashService',
    executableName: executableName,
    binDir: binDir,
    targetOs: targetOs,
    architecture: input.config.code.targetArchitecture,
    buildTags: _goBuildTags(input),
  );

  output.dependencies.add(Uri.file(coreDir.childFile('go.mod').absolute.path));
  output.dependencies.add(Uri.file(coreDir.childFile('go.sum').absolute.path));
  for (final item in coreDir.childDirectory('cmd').listSync(recursive: true)) {
    if (item case File file when file.basename.endsWith('.go')) {
      output.dependencies.add(Uri.file(file.absolute.path));
    }
  }
}

/// Desktop outbound protocols that airport subscriptions never use.
///
/// tailscale, zerotier and easytier account for about 23 MB.
const _liteGoBuildTags = [
  'with_gvisor',
  'no_tailscale',
  'no_zerotier',
  'no_easytier',
];

/// Every outbound mihomo supports.
const _fullGoBuildTags = ['with_gvisor'];

/// Build tags for the service binary.
///
/// `desktopTunOptions` in `clashService.go` defaults the TUN stack to gvisor.
/// Without `with_gvisor`, sing-tun builds a stub that only returns
/// `ErrGVisorNotIncluded`, so starting the TUN device fails immediately
/// (`start tun: gVisor is not included in this build`).
///
/// The variant comes from `hooks.user_defines.clash_service.variant` in the
/// app pubspec: `lite` (default) drops the non-airport outbounds, `full`
/// includes all of them.
List<String> _goBuildTags(BuildInput input) {
  final variant = input.userDefines['variant'];
  if (variant == null || variant == 'lite') return _liteGoBuildTags;
  if (variant == 'full') return _fullGoBuildTags;
  throw FormatException(
    'hooks.user_defines.clash_service.variant must be "lite" or "full", '
    'got $variant',
  );
}

/// Compiles a Go package into [binDir]/[executableName] and returns the output file.
Future<File> _goBuild({
  required Directory coreDir,
  required String packagePath,
  required String executableName,
  required Directory binDir,
  required OS targetOs,
  required Architecture architecture,
  required List<String> buildTags,
}) async {
  final goArchitecture = switch (architecture) {
    Architecture.arm64 => 'arm64',
    Architecture.x64 => 'amd64',
    _ => throw UnsupportedError(
      'Unsupported desktop architecture: ${architecture.name}',
    ),
  };
  final goOperatingSystem = switch (targetOs) {
    OS.macOS => 'darwin',
    OS.linux => 'linux',
    OS.windows => 'windows',
    _ => throw UnsupportedError(
      'Unsupported desktop target OS: ${targetOs.name}',
    ),
  };

  final target = binDir.childFile(executableName);
  final temporary = binDir.childFile('$executableName.tmp');
  final executable = goExecutable();
  final arguments = [
    'build',
    // Do not embed the VCS stamp: otherwise the binary hash changes on every
    // commit (even without Go changes), the installed root copy is treated as
    // stale, and the app has to reinstall the privileged service every launch.
    '-buildvcs=false',
    '-trimpath',
    // The bundled service does not need debug symbols: stripping the symbol
    // table and DWARF shrinks it by about 30%, while pclntab stays intact and
    // panic stack traces remain readable.
    '-ldflags',
    '-s -w',
    '-tags',
    buildTags.join(','),
    '-o',
    temporary.path,
    packagePath,
  ];
  // The service depends on pure-Go packages only, so CGO is disabled and no
  // C toolchain or MSYS2/UCRT environment is required on any platform.
  final environment = <String, String>{
    ...io.Platform.environment,
    'GOOS': goOperatingSystem,
    'GOARCH': goArchitecture,
    'CGO_ENABLED': '0',
  };
  final result = await io.Process.run(
    executable,
    arguments,
    workingDirectory: coreDir.path,
    environment: environment,
  );
  if (result.exitCode != 0) {
    throw io.ProcessException(
      executable,
      arguments,
      '${result.stdout}\n${result.stderr}',
      result.exitCode,
    );
  }
  _copyIfChanged(temporary, target);
  temporary.deleteSync();
  if (targetOs != .windows) {
    // Copying may not preserve the executable bit, while macOS requires the
    // bundled binary to be executable and not writable by group/others.
    final chmodResult = await io.Process.run('/bin/chmod', [
      '755',
      target.path,
    ]);
    if (chmodResult.exitCode != 0) {
      throw io.ProcessException(
        '/bin/chmod',
        ['755', target.path],
        '${chmodResult.stderr}',
        chmodResult.exitCode,
      );
    }
  }
  return target;
}

/// macOS menu bar tray (Swift package `packages/clash_tray`).
Future<void> _buildTray(
  Directory packageRoot,
  Directory binDir,
  Architecture architecture,
  BuildOutputBuilder output,
) async {
  final trayDir = packageRoot.parent.childDirectory('clash_tray');
  final tripleArchitecture = switch (architecture) {
    Architecture.arm64 => 'arm64',
    Architecture.x64 => 'x86_64',
    _ => throw UnsupportedError(
      'Unsupported macOS tray architecture: ${architecture.name}',
    ),
  };
  final triple = '$tripleArchitecture-apple-macosx12.0';

  final result = await io.Process.run('swift', [
    'build',
    '--package-path',
    trayDir.path,
    '--triple',
    triple,
    '-c',
    'release',
    '--product',
    'ClashTray',
  ]);
  if (result.exitCode != 0) {
    throw Exception('swift build failed: ClashTray.\n${result.stderr}');
  }

  final binPathResult = await io.Process.run('swift', [
    'build',
    '--package-path',
    trayDir.path,
    '--triple',
    triple,
    '-c',
    'release',
    '--show-bin-path',
  ]);
  if (binPathResult.exitCode != 0) {
    throw Exception(
      'swift build failed to locate ClashTray output.\n'
      '${binPathResult.stderr}',
    );
  }
  final sourceExecutable = _fs
      .directory((binPathResult.stdout as String).trim())
      .childFile('ClashTray');
  final trayExecutable = binDir.childFile(clashTrayExecutableName);
  _copyIfChanged(sourceExecutable, trayExecutable);

  final chmodResult = await io.Process.run('/bin/chmod', [
    '755',
    trayExecutable.path,
  ]);
  if (chmodResult.exitCode != 0) {
    throw io.ProcessException(
      '/bin/chmod',
      ['755', trayExecutable.path],
      '${chmodResult.stderr}',
      chmodResult.exitCode,
    );
  }
  output.dependencies.add(Uri.file(trayExecutable.absolute.path));

  final traySources = trayDir.childDirectory('Sources');
  if (await traySources.exists()) {
    for (final item in traySources.listSync(recursive: true)) {
      if (item case File file) {
        output.dependencies.add(Uri.file(file.absolute.path));
      }
    }
  }
  output.dependencies.add(
    Uri.file(trayDir.childFile('Package.swift').absolute.path),
  );
}

/// Locates the `go` executable.
///
/// Flutter processes started from an IDE or desktop shortcut often only have
/// system directories in `PATH`, which miss Go installed via scoop or the
/// official installer. Search `CLASHY_GO` → `GOROOT\bin` → common install
/// locations → `PATH`; fall back to plain `go` so Go reports its own error.
String goExecutable() {
  if (!io.Platform.isWindows) return 'go';

  final environment = io.Platform.environment;
  final explicitGo = environment['CLASHY_GO'];
  if (explicitGo != null && explicitGo.isNotEmpty) {
    final file = _fs.file(explicitGo);
    if (file.existsSync()) return file.path;
  }

  final candidates = <String>[];
  void addGo(String? path) {
    if (path != null && path.isNotEmpty) candidates.add(path);
  }

  addGo(
    environment['GOROOT'] == null
        ? null
        : p.join(environment['GOROOT']!, r'bin\go.exe'),
  );
  addGo(
    environment['USERPROFILE'] == null
        ? null
        : p.join(environment['USERPROFILE']!, r'scoop\shims\go.exe'),
  );
  addGo(
    environment['ProgramFiles'] == null
        ? null
        : p.join(environment['ProgramFiles']!, r'Go\bin\go.exe'),
  );
  addGo(
    environment['LOCALAPPDATA'] == null
        ? null
        : p.join(environment['LOCALAPPDATA']!, r'Programs\Go\bin\go.exe'),
  );

  for (final candidate in candidates) {
    final file = _fs.file(candidate);
    if (file.existsSync()) return file.path;
  }

  final searchPath = environment['PATH'];
  if (searchPath != null) {
    for (final directoryPath in searchPath.split(';')) {
      if (directoryPath.isEmpty) continue;
      final file = _fs.directory(directoryPath).childFile('go.exe');
      if (file.existsSync()) return file.path;
    }
  }
  return 'go';
}

/// Overwrites only when the content changed, so the hook cache is not
/// invalidated by a fresh mtime on every build.
void _copyIfChanged(File source, File target) {
  final sourceBytes = source.readAsBytesSync();
  if (target.existsSync()) {
    final targetBytes = target.readAsBytesSync();
    if (_bytesEqual(sourceBytes, targetBytes)) return;
  }
  source.copySync(target.path);
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Delivers files in the native binary directory as `bin/*` data assets.
///
/// Targets other than `OS.isDesktop` are handled by each platform's own implementation.
extension on OS {
  bool get isDesktop {
    switch (this) {
      case .macOS || .windows || .linux:
        return true;
    }
    return false;
  }
}
