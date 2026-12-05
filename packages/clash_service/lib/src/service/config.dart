import 'dart:io';

/// macOS 托盘的可执行文件名。
const clashTrayExecutableName = 'clashyTray';

/// 桌面服务端在 macOS/Linux 上的可执行文件名。
const clashServiceExecutableName = 'clashyService';

/// 桌面服务端在 Windows 上的可执行文件名。
const clashWindowsServiceExecutableName = 'clashyservice.exe';

/// 随包原生二进制在 Flutter 资源里的包目录。
const clashServiceAssetPackagePath = 'packages/clash_service';

/// 原生二进制（服务端、托盘）的稳定输出目录，相对 `packages/clash_service`
/// 包根目录。
///
/// 产物先落在这里，再由该包的构建钩子作为 `bin/*` 数据资产交付；不放进每次
/// 构建都会被整体删除的临时输出目录。
const clashNativeBinDirRelativePath = 'build/bin';

/// 桌面服务版本号，必须与 Go 服务端的 `serviceVersion`
/// (`packages/clash_core/core/internal/clashsvc/clashService.go`) 保持一致。
///
/// `ClashService.updateDesktopServiceIfOutdated` 用它判断是否需要重装服务。
const version = '0.0.3';

/// 桌面服务控制 API 的 IPC 端点，与 Go 服务端的监听地址一致。
String get clashSocket {
  if (!Platform.isWindows) {
    return '/tmp/clashy/clash_service.sock';
  }

  return r'\\.\pipe\clashy\clash_service.pipe';
}
