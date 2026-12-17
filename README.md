# Clashy

基于 Flutter 与 [mihomo](https://github.com/MetaCubeX/mihomo) 内核的跨平台 Clash 客户端，支持 Windows、macOS、Linux、Android 与 iOS。

[![Flutter](https://img.shields.io/badge/Flutter-3.49+-02569B?logo=flutter&logoColor=white)](https://flutter.dev)
[![Go](https://img.shields.io/badge/Go-1.21+-00ADD8?logo=go&logoColor=white)](https://go.dev)
[![License](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## 功能

- **代理控制**：启动/停止代理、TUN 模式开关、代理模式切换（规则/全局/直连），桌面端支持只开本地端口而不接管系统流量。
- **订阅管理**：添加、编辑订阅链接与更新间隔，到期自动刷新并热更新内核配置。
- **连接查看**：实时查看当前连接与流量，支持搜索与关闭单条连接。
- **配置能力**：模式、Tun、IPv6、Stack Mode（`system`/`gvisor`/`mixed` 等）、Mixed Port、Allow Lan。
- **Profile 脚本**：使用 JavaScript 脚本改写订阅配置，脚本在刷新订阅时由内核内的纯 Go `goja` 解释器执行。
- **应用列表**：Android 端按应用配置代理白名单/黑名单。
- **WebDAV 备份**：将配置备份到自建的 WebDAV 服务。
- **桌面体验**：系统托盘、窗口位置记忆、随系统启动的特权守护进程。

## 平台支持

| 平台 | 内核运行形态 | 特权 | 说明 |
| --- | --- | --- | --- |
| Windows | `clashyService` Windows 服务（LocalSystem） | 服务自建 Wintun 与路由 | 命名管道 IPC，托盘由 `packages/clash_tray` 提供 |
| macOS | `clashyService` LaunchDaemon（root） | 守护进程自建 TUN | Unix socket IPC |
| Linux | systemd system unit（root） | 守护进程自建 TUN | Unix socket IPC |
| Android | `libclash.so` 加载于 `:vpn` 进程 | App 建 TUN（`VpnService`），内核接管 fd | JNI 桥接，支持分应用代理 |
| iOS | Go core 随 `PacketTunnel` 扩展静态链接 | 扩展建 TUN | 配置通过 App Group 共享 |

移动端由 App 建立 TUN 并把 fd 交给内核，桌面端由特权守护进程自行创建/配置 TUN。各平台的具体差异见 [`packages/clash_core/core/PLATFORMS.md`](packages/clash_core/core/PLATFORMS.md)。

## 项目结构

```text
.
├── lib/                     # Flutter 应用
│   ├── _route/              # 路由声明（NavRoutes 由 RouterPage 生成）
│   ├── event/               # 跨页面事件接口与实现
│   ├── pages/               # 功能页面：home / clash_settings / application_list / webdav_backup / splash
│   └── main.dart
├── packages/
│   ├── clash_core/          # Go 内核（基于 mihomo）与 Dart FFI/JNI 绑定、构建 hook
│   ├── clash_service/       # 各平台服务安装/控制与 IPC 客户端
│   ├── clash_service_android/  # Android VPN 后端（pigeon + JNI）
│   ├── clash_tray/          # macOS 菜单栏托盘
│   ├── common/              # 共享基础组件、存储、颜色与工具扩展
│   ├── app_colors/          # build_runner 颜色主题生成器
│   ├── dart_ipc/            # 跨平台 IPC 库
│   ├── install_apps/        # Android 已安装应用读取
│   └── js_interpreter/      # js_interpreter 0.0.5 补丁副本（由 dependency_overrides 生效）
├── assets/
├── tools/                   # 辅助脚本（清理构建残留等）
└── test/
```

应用使用 [`nop`](https://pub.dev/packages/nop) 与 `flutter_nop` 做响应式状态与生命周期管理；相关约定见 [`AGENTS.md`](AGENTS.md)。

## 环境要求

- Flutter（master 通道，Dart 3.14+，当前开发版本 `Flutter 3.49.0-1.0.pre` / `Dart 3.14.0-271.0.dev`）
- Go 1.21+：构建 Flutter 工程时 `packages/clash_core/hook/build.dart` 会自动编译 Go 内核
- Android 构建需要可用的 Android NDK；桌面平台需要对应的本机 C 工具链
- 首次使用 data asset 需执行 `flutter config --enable-dart-data-assets`

> 仓库通过 `dependency_overrides` 把 `flutter_nop`、`nop`、`overlays`、`ui_widgets`、`nop_gen` 指向同级目录 `../packages/*`，请把这些姐妹仓库放在同一父目录下。

## 构建

```sh
flutter pub get

# 运行 / 构建
flutter run
flutter build windows --release
flutter build macos --release
flutter build linux --release
flutter build apk --release
flutter build ipa --release
```

## Release 构建

Release 构建会剥离随包 Go 内核的调试信息（iOS Debug 配置保留 Go 调试符号）。调试其他原生内核时设置 `CLASH_CORE_KEEP_DEBUG_SYMBOLS=1`。Android Release 同时启用 R8 与资源压缩，并压缩打包 native 库以减小安装包体积；插件的 consumer rules 会保留 JNI 入口类。

为了减小 Flutter 应用二进制体积，可以把 Dart 符号拆分到安装包之外，并按版本归档生成的符号文件：

```sh
flutter build appbundle --release --obfuscate --split-debug-info=build/symbols/android
flutter build apk --release --split-per-abi --obfuscate --split-debug-info=build/symbols/android
flutter build ipa --release --obfuscate --split-debug-info=build/symbols/ios
flutter build macos --release --obfuscate --split-debug-info=build/symbols/macos
flutter build linux --release --obfuscate --split-debug-info=build/symbols/linux
flutter build windows --release --obfuscate --split-debug-info=build/symbols/windows
```

应用商店分发优先使用 Android App Bundle，由 Google Play 生成按 ABI 拆分的下载包；直接分发 APK 时使用 `--split-per-abi` 并按设备架构分发对应的 APK。

## 文档

- [`AGENTS.md`](AGENTS.md)：项目约定、架构与开发注意事项
- [`packages/clash_core/core/PLATFORMS.md`](packages/clash_core/core/PLATFORMS.md)：五平台内核形态与跨平台改动须知
- [`packages/clash_service/README.md`](packages/clash_service/README.md)：桌面服务与 iOS Packet Tunnel 生命周期
- [`tools/README.md`](tools/README.md)：清理构建缓存的脚本用法

## License

[MIT](LICENSE)