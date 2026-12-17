# Cross-Platform Change Notes

This Go core serves five platforms, but runs in only two modes. Before changing code, confirm which layer you are changing; otherwise it is easy to verify on only one platform.

## 1. The Two Modes

| Platform | Who loads the core | Entry point | Control API |
| --- | --- | --- | --- |
| Android | `libclash.so`, loaded in the `:vpn` process (`ClashVpnService`); Kotlin calls it via JNI | `//export` functions in `main.go` + `jni_android.go` | `serveProfileAPI` -> `<configDir>/cs.sock`; same routes, but start/stop are owned by the app and calls return 'the tunnel is started by the app' |
| iOS | device-only archive linked by PacketTunnel | same (no JNI, C exports) | same |
| macOS | standalone privileged daemon `clashyService` (launchd, system domain, root) | `cmd/clashService` -> `runPlatformService()` | full `Route()` table, `/tmp/clashy/clash_service.sock` |
| Linux | systemd service, root | same | same |
| Windows | Windows service, LocalSystem | same | named pipe `\\.\pipe\clashy\clash_service.pipe` |

In one sentence: **on mobile the app creates TUN and the core takes over the fd; on desktop the daemon creates TUN itself**. The mobile core has no root; the desktop daemon does.

## 2. Five Questions Before Changing One Place

**1. Does the `Host` interface need implementations on both sides?**

`Host` in `internal/clashservice/clashService.go` has two implementations: `desktopHost` (daemon, full) and `tunnelHost` (mobile, only the profile half). Adding a method to the interface means changing both.

If only one side can provide a capability, use an optional interface with a type assertion instead of extending `Host`:

```go
type StartReporter interface {
    ReportStart(ok bool, message string)
}

if reporter, ok := h.(StartReporter); ok { ... }
```

**2. Is the new route wired up on both sides?**

`Route()` is the shared route table used by both desktop and tunnel. But **streaming endpoints cannot go through `Route`**: it wraps `{code,msg,data}` and writes once, so it does not support long-lived connections. `/clash/events` is therefore dispatched separately in two places:

- Tunnel: check `r.URL.Path == EventsPath` in `ServeTunnel`'s `handle`
- Desktop: the same check in `handleHTTP`

Add both when introducing a streaming endpoint; missing one returns 404 on that platform — this was the cause of delayed `isRunning` on macOS and took a long time to find.

**3. Is the status real?**

`Status() (started, vpn bool)` must return real state:

- `tunnelHost`: `vpn := h.vpnActive != nil && h.vpnActive()`
- `desktopHost`: `core.status()` -> `(proxyActive, runtimeVPN)`

Never hardcode `true`. An earlier implementation always returned `true,true`, so with 'proxy off, core kept' the app still showed VPN as on and the home page kept spinning.

**4. Does every platform have this capability?**

| Capability | Android | iOS | Desktop |
| --- | --- | --- | --- |
| `establish()` to get an fd | yes (VpnService) | uses socketpair | no |
| `protect(fd)` | yes, required or traffic loops | n/a | n/a |
| Creates TUN itself | no (`cmfa` tag makes sing-tun adopt the fd) | no | yes |
| Foreground notification / traffic display | yes | no | menu bar |

Shared code must not assume an fd exists or that `protect` is available. Files that look generic, like `traffic.go`, actually only have Android consumers.

**5. IPC paths and length**

`SocketPath()` handles two things: named pipes on Windows, and Darwin's 100-byte `sun_path` limit (moves up one level when the iOS App Group prefix is very long). Reuse this function when adding sockets; do not build paths by hand.

## 3. Platform-Specific Files

| File | Tag | Purpose |
| --- | --- | --- |
| `jni_android.go` / `jni_android.c` | `android` | JNI bridge: start / prepare / startTun / stop / stopTun / traffic callback |
| `internal/clashservice/clashService_darwin.go` | `darwin` | launchd entry point, SIGTERM |
| `internal/clashservice/clashService_linux.go` | `linux` | systemd entry point |
| `internal/clashservice/clashService_windows.go` | `windows` | Windows service entry point |
| `internal/clashservice/clashService_unix.go` | `darwin \|\| linux` | Unix socket listener |
| `internal/clashservice/peercred_darwin.go` | `darwin` | Peer UID check (`LOCAL_PEERCRED`) |
| `internal/clashservice/peercred_linux.go` | `linux` | Peer UID check (`SO_PEERCRED`) |
| `main.go`, `traffic.go`, `clashService.go` | no tag | Shared; `main.go` still has iOS/Android runtime branches, grep comments before changing |

## 4. Builds and Caches

| Target | Built by | Output |
| --- | --- | --- |
| Android `.so` | `packages/clash_core/hook` -> `lib/build_clash.dart` | `c-shared`, tags `with_gvisor,cmfa`, CC is NDK clang `--target=aarch64-linux-android<api>` |
| iOS | not built in this repository | device-only archive linked by PacketTunnel |
| Desktop daemon | `packages/clash_service/hook` -> `bin/clashyService` | DataAsset bundled into the app, copied to `/Library/Application Support/Clashy/bin/` on install (macOS) |

**Always run `flutter clean` after changing Go code.** The hook's dependency check does not notice content changes and reuses the previously compiled binary. The symptom: the source clearly changed, but behavior on device/desktop is unchanged and logs do not match.

Quick local check (no Flutter needed):

```sh
cd packages/clash_core/core
go vet ./...
go build -buildmode=c-shared -tags with_gvisor -o /tmp/libclash_check.dylib .
go test ./internal/clashservice/
```

## 5. Verification Matrix

| Platform | How to verify |
| --- | --- |
| Android | `adb install -r` (keeps data), `adb logcat -s ClashVpnService:* flutter:*`, `adb shell ip -o link \| grep tun0` |
| macOS | Restart the app to reinstall the daemon, `curl --unix-socket /tmp/clashy/clash_service.sock http://localhost/clash/status`, `ifconfig \| grep utun` |
| Linux | `systemctl restart clashyService`, same curl |
| Windows | `sc query`, pipe at `\\.\pipe\clashy\clash_service.pipe` |

Streaming endpoints need a separate check: `curl -N` keeps receiving lines, not just the first frame.

## 6. Known Pitfalls

1. **Hook cache**: see above; `flutter clean` is the only reliable remedy.
2. **R8 obfuscation**: Kotlin classes resolved by name through JNI from Dart (pigeon's `VpnApiRegistrar`, `FlutterError`, and the plugin entry `ClashServiceAndroidPlugin`) must be kept in `android/app/proguard-rules.pro`. When obfuscated, JNI cannot find the class and code usually degrades silently, making it hard to spot.
3. **Android process boundary**: Go and Kotlin share the `:vpn` process, so Kotlin can call Go via JNI directly; but Flutter is in the main process, and cross-process communication can only use Binder (`ResultReceiver`) or cs.sock. Do not assume you can pass objects.
4. **cs.sock exists != VPN on**: after stopping the proxy the core and socket remain. TUN state can only be judged from `Status().vpn`.
5. **The daemon is root, the app is not**: what the daemon can do does not mean the app layer can; keep permission-related logic in the daemon.
6. **Daemon upgrades need a version bump**: `serviceVersion` (Go constant) and `version` in `packages/server/lib/server.dart` together decide whether the app reinstalls the daemon. Changing Go behavior without bumping the version leaves the old binary running in production. Bump both together.

## 7. Pre-Commit Checklist

- [ ] Do changed files have build tags? Have they been compiled on the other platforms (at least one cross-platform `go vet`)?
- [ ] Are both `Host` implementations handled?
- [ ] Is the new route mounted in both `handleHTTP` (desktop) and `ServeTunnel` (tunnel)? Do streaming endpoints bypass the `Route` envelope?
- [ ] Does `Status()` return real state without constant short-circuits?
- [ ] Are Android's `protect` and fd lifetime leak-free (`stopTun` must explicitly close the fd)?
- [ ] Changed Go: `flutter clean` + rebuild; use `adb install -r` on Android; confirm the daemon version was bumped on desktop
- [ ] Test on at least one mobile and one desktop platform, not just unit tests