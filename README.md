# Clashy

A cross-platform Clash client built with Flutter and the [mihomo](https://github.com/MetaCubeX/mihomo) core, supporting Windows, macOS, Linux, and Android.

[![Flutter](https://img.shields.io/badge/Flutter-3.49+-02569B?logo=flutter&logoColor=white)](https://flutter.dev)
[![Go](https://img.shields.io/badge/Go-1.21+-00ADD8?logo=go&logoColor=white)](https://go.dev)
[![License](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## Features

- **Proxy control**: start/stop the proxy, toggle TUN mode, switch proxy mode (rule/global/direct). On desktop, the local proxy ports can run without taking over system traffic.
- **Subscriptions**: add and edit subscription URLs and update intervals; profiles refresh automatically when due and hot-reload the core config.
- **Connections**: view active connections and traffic in real time, with search and per-connection close.
- **Configuration**: mode, TUN, IPv6, stack mode (`system`/`gvisor`/`mixed`, etc.), mixed port, and Allow LAN.
- **Profile scripts**: rewrite subscription configs with JavaScript scripts executed by the pure-Go `goja` interpreter inside the core whenever a profile refreshes.
- **App list**: per-app allow/disallow proxy lists on Android.
- **WebDAV backup**: back up your configuration to your own WebDAV server.
- **Desktop experience**: system tray, window geometry persistence, and a privileged daemon that starts with the system.

## Platform Support

| Platform | How the core runs | Privileges | Notes |
| --- | --- | --- | --- |
| Windows | `clashyService` Windows service (LocalSystem) | Service creates Wintun and routes itself | Named-pipe IPC; system tray provided by `packages/clash_tray` |
| macOS | `clashyService` LaunchDaemon (root) | Daemon creates its own TUN | Unix socket IPC |
| Linux | systemd system unit (root) | Daemon creates its own TUN | Unix socket IPC |
| Android | `libclash.so` loaded in the `:vpn` process | App creates TUN (`VpnService`), core takes over the fd | JNI bridge, per-app proxy support |

On mobile, the app establishes the TUN device and hands the fd to the core; on desktop, the privileged daemon creates and configures the TUN device itself. See [`packages/clash_core/core/PLATFORMS.md`](packages/clash_core/core/PLATFORMS.md) for platform-specific details.

## Project Structure

```text
.
├── lib/                     # Flutter app
│   ├── _route/              # Route declarations (NavRoutes generated from RouterPage)
│   ├── event/               # Cross-page event interfaces and implementations
│   ├── pages/               # Pages: home / clash_settings / application_list / webdav_backup / splash
│   └── main.dart
├── packages/
│   ├── clash_core/          # Go core (mihomo-based), Dart FFI/JNI bindings, and build hooks
│   ├── clash_service/       # Service install/control and IPC client for each platform
│   ├── clash_service_android/  # Android VPN backend (pigeon + JNI)
│   ├── clash_tray/          # macOS menu bar tray
│   ├── common/              # Shared widgets, storage, color themes, and utility extensions
│   ├── app_colors/          # build_runner generator for theme color classes
│   ├── dart_ipc/            # Cross-platform IPC library
│   ├── install_apps/        # Read installed Android apps
│   └── js_interpreter/      # Patched copy of js_interpreter 0.0.5 (active via dependency_overrides)
├── assets/
├── tools/                   # Helper scripts (e.g. clean build caches)
└── test/
```

The app uses [`nop`](https://pub.dev/packages/nop) and `flutter_nop` for reactive state and lifecycle management; see [`AGENTS.md`](AGENTS.md) for conventions.

## Requirements

- Flutter (master channel, Dart 3.14+; currently developed against `Flutter 3.49.0-1.0.pre` / `Dart 3.14.0-271.0.dev`)
- Go 1.21+: `packages/clash_core/hook/build.dart` compiles the Go core automatically during Flutter builds
- Android builds need a working Android NDK. Desktop builds compile the Go service with `CGO_ENABLED=0`, so no gcc or MSYS2/UCRT environment is required (macOS also needs `swift` for the tray binary)
- Run `flutter config --enable-dart-data-assets` once before using data assets

> `dependency_overrides` points `flutter_nop`, `nop`, `overlays`, `ui_widgets`, and `nop_gen` at sibling directories under `../packages/*`; keep those repositories next to this one.

## Build

```sh
flutter pub get

# Run / build
flutter run
flutter build windows --release
flutter build macos --release
flutter build linux --release
flutter build apk --release

# Release packages into dist/ (windows / macos / linux / android / aab / all)
dart run tools/bin/package.dart windows
dart run tools/bin/package.dart android --split
```

## Release Builds

Release builds strip Go debug information from the bundled core; set `CLASH_CORE_KEEP_DEBUG_SYMBOLS=1` when debugging native cores. Android release builds also enable R8, resource shrinking, and compressed native-library packaging to reduce APK size; the plugin's consumer rules preserve JNI entry-point classes.

To shrink Flutter application binaries, split Dart symbols out of the installers and archive the generated symbols per release:

```sh
flutter build appbundle --release --obfuscate --split-debug-info=build/symbols/android
flutter build apk --release --split-per-abi --obfuscate --split-debug-info=build/symbols/android
flutter build macos --release --obfuscate --split-debug-info=build/symbols/macos
flutter build linux --release --obfuscate --split-debug-info=build/symbols/linux
flutter build windows --release --obfuscate --split-debug-info=build/symbols/windows
```

Prefer the Android App Bundle for Play Store distribution; Google Play generates ABI-specific downloads. For direct APK distribution, use `--split-per-abi` and ship the APK matching each device architecture.

## Documentation

- [`AGENTS.md`](AGENTS.md): project conventions, architecture, and development notes
- [`packages/clash_core/core/PLATFORMS.md`](packages/clash_core/core/PLATFORMS.md): how the core runs on each platform and cross-platform change notes
- [`packages/clash_service/README.md`](packages/clash_service/README.md): desktop service lifecycle and platform service API
- [`tools/README.md`](tools/README.md): build-cache cleanup script usage

## License

[MIT](LICENSE)