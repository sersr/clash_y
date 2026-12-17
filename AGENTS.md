# Project Conventions

## Project Structure

- Flutter feature pages live under `lib/pages/<feature>/`; the page entry file goes at the root of that directory.
- Page state controllers go in `controller/`, reusable local widgets in `widget/`. See `lib/pages/home/` and `lib/pages/application_list/` for reference.
- Page controllers follow Home's lifecycle and dependency-injection pattern: use `NopLifecycle`, register via `router.put(() => Controller())` in `initController()`, and retrieve with `getType()` / `context.getType()` in the page or controller. Do not create or dispose controllers manually in pages.
- Cross-page event interfaces go in `lib/event/base/`, implementations in `lib/event/impl/`; combine them through a `Repository` and provide to pages and controllers.
- Page routes are declared centrally in `lib/_route/routes.dart`; register sub-pages via `RouterPage` to generate routes, and navigate with the generated `NavRoutes.<name>().go()` instead of `Navigator.push`.
- `*.g.dart` files are generated. Edit the source and annotations, then regenerate; never edit generated files directly.
- Shared base types, storage, and common widgets used by multiple features go in `packages/common/`; do not copy generic implementations into individual page directories.
- Before styling a page, check whether `packages/common/` already provides the needed widget; prefer reusing `common` buttons, dialogs, system bars, etc., instead of building a separate set. If a shared style is genuinely missing, extend `common` and export it from `common.dart`.

## Reuse and Constants

- Define a constant with a given meaning in exactly one place; reference the same variable elsewhere, without duplicating hardcoded values or declaring copies.
- `packages/js_interpreter` is a patched copy of upstream `js_interpreter` 0.0.5 (fixes only the parser's super/await scan on object spread `{...x}`), activated via root `pubspec.yaml`'s `dependency_overrides`. Remove the override and copy once upstream is fixed.
- Reuse existing implementations first; extract shared code only when it truly reduces duplication without adding unnecessary abstraction or complexity.
- macOS service install paths, plist contents, and registration scripts are maintained only in `packages/clash_service/lib/src/service/clash_service_macos_cmd.dart`; callers reuse the exported API and must not copy `/Library/Application Support/Clashy/bin/`, `/Library/LaunchDaemons`, `~/Library/LaunchAgents` paths, or plist text.
- Do not put the macOS service copy in `/Library/PrivilegedHelperTools`: that directory is evaluated by AppleSystemPolicy, and ad-hoc-signed development builds are rejected outright, causing launchd to restart endlessly and the app to think the service is not installed and re-prompt for privileges on every boot. A root-owned regular system directory already satisfies the "user cannot replace" requirement.

## Desktop Daemon and Native Binaries

- The desktop daemon is written in Go under `packages/clash_core/core/cmd/`; `go build ./cmd` produces `clashyService` (`clashyservice.exe` on Windows), and its `serviceVersion` must match `version` in `packages/server/lib/server.dart`.
- On every platform the daemon runs with privileges and creates/configures the TUN device itself: a `LocalSystem` service on Windows (creates Wintun and writes routes itself), a root LaunchDaemon under `/Library/LaunchDaemons` on macOS, and a root systemd system unit on Linux. Do not introduce a separate tun-helper process or IPC proxy.
- The macOS tray is a LaunchAgent in the user's GUI session, installed in the current user's `~/Library/LaunchAgents` (no root needed; moving the app only rewrites this user plist). A system-domain daemon has no WindowServer connection, so it cannot launch the tray or draw the menu bar itself.
- State and logs written by the daemon live in machine-level directories (macOS `/Library/Application Support/Clashy`, Windows `%ProgramData%\Clashy`, Linux `/var/lib/clashy`), never in the user-writable profile directory.
- The privileged daemon's control surface only admits the desktop user who installed it: the installer passes the uid/SID as `--allowed-uid` / `--allowed-sid` (macOS plist, Linux unit, Windows `sc binPath`); the service verifies the uid via peer credentials on accept, or builds the pipe DACL from that SID. root/SYSTEM/Administrators are always allowed. Do not fall back to a `0666` socket or a `BU` pipe descriptor.
- The privileged service must not follow symlinks in user-writable directories as root: config entry points reject symlinks and non-regular `config.yaml` files; apply the same checks when adding new file-reading paths.
- `packages/server` only keeps `ApiResp`, `ClashProfile`, IPC endpoint constants shared between the Flutter side and the daemon, plus Windows SCM service/TUN install, start/stop, and uninstall; do not add daemon runtime logic there.
- The bundled native binaries for the three desktop platforms (the service and the macOS tray) are built by `packages/clash_service/hook/`; outputs first go to `packages/clash_service/build/bin`, then ship as `bin/*` DataAssets.
- These two Go binaries are always built with `CGO_ENABLED=0` (no cgo packages in the dependency graph, so no gcc or MSYS2/UCRT C toolchain is needed); do not introduce cgo dependencies into them.
- These two Go binaries must be built with `-tags with_gvisor` (`goBuildTags` in the hook); desktop TUN defaults to the gvisor stack, and without the tag starting TUN fails with `gVisor is not included in this build`. Include the tag in manual `go build` verification too. The hook uniformly strips debug symbols with `-ldflags '-s -w'` (about 30% smaller, panic traces still readable).
- Subscription refresh (download, profile script, app-owned key overrides, write back `config.yaml` while keeping `.bak`) has a single implementation: `core/internal/profilerefresh`, entry point `RefreshFile`. The desktop daemon, Android VPN service, and iOS Packet Tunnel all call it; do not reimplement download or YAML/JS handling in Kotlin/Swift. Scripts (JavaScript) run on pure-Go `goja` without cgo: scripts receive the global `profileConfig`, must define `main(config)` and return a config object; returning a JSON string or any other type is treated as failure (the Dart side keeps the same contract when writing the first config). Timeout is 5s; on failure keep the original config; the script runs first, then app-managed keys (`mixed-port`/`mode`/`tun`/`dns`, etc.) are re-applied over the file.
- Subscription refresh scheduling also has a single implementation: `core/internal/profileschedule` (minimum interval, due `settle` wait) combined with `core/internal/clashservice` (`POST /clash/profile`, `POST /clash/refresh`, `GET /clash/schedule`). The desktop daemon calls the Go packages directly; on mobile, the tunnel process serves the same HTTP API on `<configDir>/cs.sock` (falling back to the parent directory when the Darwin path exceeds 100 bytes); the timer also lives in the tunnel process (`internal/profilescheduler`, wired up by `internal/clashservice`'s `ServeTunnel`), downloading and hot-updating via `hub.ApplyConfig` when due (TUN is created directly by `startTun` and is not tracked in mihomo's listener registry, so it is not rebuilt). Only the app (`packages/clash_service`'s `ClashServiceApi`, given the tunnel socket path on mobile) calls this API; Kotlin/Swift no longer have control clients, timers, or scheduling state: platform code only starts/stops the core and prepares the tun fd. Do not compute due times/intervals yourself, and do not persist scheduling fields such as `profile_refresh.json` or `profileUrl`; `lastUpdate` is recorded by the core after every attempt (failures count too).
- GeoIP/GeoSite data referenced by configs is pre-downloaded by `core/internal/geoensure` (multiple mirrors, atomic write, size validation), invoked from Go's `prepare`/`startTun`; on Android, `ClashCore.prepare(configDir)` must be called **before** `establishTun()`. Once TUN is up, the default route belongs to the tunnel and the core's own DNS/downloads fall into a black hole, manifesting as `lookup ...: no such host`, failed resolution, the VPN being torn down right after it is set up.

## Flutter Reactive State

- Page and controller state follows the project's existing reactive style: create observables with `.al`, and read/update state in the UI with `Cs`.
- Do not switch such state to `ChangeNotifier` / `AnimatedBuilder` unless the state explicitly needs Flutter's native listener model.

## App Package Name List

- Keep the list free of duplicates when adding or modifying package names; preserve the list format when saving.

## Git Commits

- Do not add author or co-author signatures (including `Co-authored-by` trailers) to Git commit messages, and do not specify the author via `--author`.

## Flutter Apple Platform Dependencies

- Flutter iOS/macOS projects prefer Swift Package Manager (SPM) for native dependencies; SPM is enabled by default since Flutter 3.44. Do not add CocoaPods/Podfile integration to the app.
- Flutter plugins in the project should provide a `Package.swift` for each platform and place sources under the SwiftPM package's `Sources/<target>/`; if a plugin still needs to support non-migrated Flutter projects, keep and maintain the Podspec as well.
- After changing native dependencies, run `flutter pub get` and verify the corresponding Apple platform build; do not rely on `pod install`.