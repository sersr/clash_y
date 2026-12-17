import 'dart:io';

/// Executable file name of the macOS tray.
const clashTrayExecutableName = 'clashyTray';

/// Executable file name of the desktop service on macOS/Linux.
const clashServiceExecutableName = 'clashyService';

/// Executable file name of the desktop service on Windows.
const clashWindowsServiceExecutableName = 'clashyservice.exe';

/// Package directory of bundled native binaries in Flutter assets.
const clashServiceAssetPackagePath = 'packages/clash_service';

/// Stable output directory for native binaries (service, tray), relative to the `packages/clash_service`
/// package root.
///
/// Outputs land here first, then the package's build hook delivers them as `bin/*` data assets; do not put them in a
/// temporary output directory wiped on every build.
const clashNativeBinDirRelativePath = 'build/bin';

/// Desktop service version, which must match the Go service's `serviceVersion`
/// (`packages/clash_core/core/internal/clashservice/clashService.go`).
///
/// `ClashService.updateDesktopServiceIfOutdated` uses it to decide whether to reinstall the service.
const version = '0.0.3';

/// IPC endpoint of the desktop service control API, matching the Go service's listen address.
String get clashSocket {
  if (!Platform.isWindows) {
    return '/tmp/clashy/clash_service.sock';
  }

  return r'\\.\pipe\clashy\clash_service.pipe';
}
