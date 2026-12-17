import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

Future<void> buildClash(BuildInput input, BuildOutputBuilder output) async {
  final code = input.config.code;
  final targetOs = code.targetOS;
  final isFlutter = input.userDefines['isFlutter'] == true;

  // iOS runs the Go core in PacketTunnel, which links a device-only archive.
  if (targetOs == OS.iOS) return;

  // Desktop platforms use clash_service instead of loading the FFI library
  // directly, so the hook only builds code assets for Android here.
  if (isFlutter) {
    switch (targetOs) {
      case .macOS || .windows || .linux:
        return;
    }
  }

  final targetArchitecture = _goArchitecture(code.targetArchitecture);
  final goDirectory = input.packageRoot.resolve('core/');

  final outputName = targetOs.dylibFileName('clash');
  // When cross-building Android from a Windows host, the path must still be
  // given in Windows form; otherwise Go treats `/C:/...` as a `C:` directory
  // under the root and fails.
  var outputPath = input.outputDirectory
      .resolve(outputName)
      .toFilePath(windows: Platform.isWindows);

  output.dependencies.add(goDirectory);
  output.dependencies.add(goDirectory.resolve('go.mod'));
  if (targetOs == OS.android) {
    output.dependencies.add(goDirectory.resolve('jni_android.go'));
    output.dependencies.add(goDirectory.resolve('jni_android.c'));
  }

  final path = Platform.environment['PATH'] != null
      ? '${Platform.isWindows ? ';' : ':'}${Platform.environment['PATH']}'
      : '';

  final environment = <String, String>{
    'CGO_ENABLED': '1',
    'GOOS': _goOperatingSystem(targetOs),
    'GOARCH': targetArchitecture,
    'PATH': path,
  };
  final compiler = code.cCompiler?.compiler;
  if (compiler != null) {
    final compilerPath = compiler.toFilePath();
    if (targetOs == OS.android) {
      final target = _androidTarget(
        code.targetArchitecture,
        code.android.targetNdkApi,
      );
      environment['CC'] = '$compilerPath --target=$target';
    } else {
      environment['CC'] = compilerPath;
    }
  }
  if (targetOs == OS.macOS && Platform.isMacOS) {
    final sdkResult = await Process.run('xcrun', [
      '--sdk',
      'macosx',
      '--show-sdk-path',
    ]);
    if (sdkResult.exitCode == 0) {
      environment['SDKROOT'] = (sdkResult.stdout as String).trim();
    }
  }

  // `cmfa` selects the VpnService friendly TUN implementation: sing-tun then
  // adopts the file descriptor handed over by the Android app instead of
  // creating and routing a tun device of its own, which needs root.
  final tags = <String>['with_gvisor', if (targetOs == OS.android) 'cmfa'];

  final arguments = <String>[
    'build',
    '-buildmode=c-shared',
    '-trimpath',
    if (Platform.environment['CLASH_CORE_KEEP_DEBUG_SYMBOLS'] != '1') ...[
      '-ldflags',
      '-s -w',
    ],
    '-o',
    outputPath,
    '-tags',
    tags.join(','),
    '.',
  ];

  await Process.run(
    'go',
    ['mod', 'tidy'],
    workingDirectory: goDirectory.toFilePath(),
    environment: environment,
  );

  final result = await Process.run(
    'go',
    arguments,
    workingDirectory: goDirectory.toFilePath(),
    environment: environment,
  );

  if (result.exitCode != 0) {
    throw ProcessException(
      'go',
      arguments,
      '${result.stdout}\n${result.stderr}',
      result.exitCode,
    );
  }

  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: 'src/clash_core.dart',
      file: .file(outputPath),
      linkMode: DynamicLoadingBundled(),
    ),
  );
}

String _goArchitecture(Architecture architecture) => switch (architecture) {
  Architecture.arm => 'arm',
  Architecture.arm64 => 'arm64',
  Architecture.ia32 => '386',
  Architecture.x64 => 'amd64',
  Architecture.riscv32 => 'riscv32',
  Architecture.riscv64 => 'riscv64',
  _ => throw UnsupportedError(
    'Unsupported Go architecture: ${architecture.name}',
  ),
};

String _goOperatingSystem(OS operatingSystem) => switch (operatingSystem) {
  OS.macOS => 'darwin',
  final os => os.name,
};

String _androidTarget(Architecture architecture, int api) =>
    switch (architecture) {
      Architecture.arm => 'armv7a-linux-androideabi$api',
      Architecture.arm64 => 'aarch64-linux-android$api',
      Architecture.ia32 => 'i686-linux-android$api',
      Architecture.x64 => 'x86_64-linux-android$api',
      Architecture.riscv64 => 'riscv64-linux-android$api',
      _ => throw UnsupportedError(
        'Unsupported Android architecture: ${architecture.name}',
      ),
    };
