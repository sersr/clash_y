# 跨平台改动须知

这份 Go core 同时服务于五个平台，但只有两种运行形态。改代码前先确认自己改的是哪一层，否则很容易只在一个平台上验证通过。

## 一、两种形态

| 平台 | 谁加载 core | 入口 | 控制 API |
| --- | --- | --- | --- |
| Android | `libclash.so`，加载在 `:vpn` 进程（`ClashVpnService`）里，Kotlin 通过 JNI 调用 | `main.go` 的 `//export` 函数 + `jni_android.go` | `serveProfileAPI` → `<configDir>/cs.sock`；路由同表，但 start/stop 由 App 负责，调用返回「the tunnel is started by the app」 |
| iOS | device-only archive，由 PacketTunnel 链接 | 同上（无 JNI，走 C 导出） | 同上 |
| macOS | 独立特权 daemon `clashyService`（launchd，system 域，root） | `cmd/clashService` → `runPlatformService()` | `Route()` 全量路由，`/tmp/clashy/clash_service.sock` |
| Linux | systemd 服务，root | 同上 | 同上 |
| Windows | Windows 服务，LocalSystem | 同上 | 命名管道 `\\.\pipe\clashy\clash_service.pipe` |

一句话区分：**移动端是「App 建 TUN，core 接管 fd」，桌面是「daemon 自己建 TUN」**。前者 core 没有 root，后者有。

## 二、改一处之前要问的五个问题

**1. `Host` 接口是不是两边都要实现**

`internal/clashservice/clashService.go` 里的 `Host` 有两个实现：`desktopHost`（daemon，全量）和 `tunnelHost`（移动端，只有 profile 那半）。往接口里加方法意味着两边都得改。

如果只有一端能提供，用可选接口加类型断言，别扩 `Host`：

```go
type StartReporter interface {
    ReportStart(ok bool, message string)
}

if reporter, ok := h.(StartReporter); ok { ... }
```

**2. 新路由在两端都挂上了吗**

`Route()` 是共享路由表，桌面和隧道都经过它。但**流式接口不能走 `Route`**：它统一包 `{code,msg,data}` 并一次性写完，不支持长连接。`/clash/events` 因此在两处单独分流：

- 隧道：`ServeTunnel` 的 `handle` 里判断 `r.URL.Path == EventsPath`
- 桌面：`handleHTTP` 里同样判断

新增流式端点时这两处都要加，漏一个就会在该平台返回 404 —— macOS 上 `isRunning` 延迟就是这个原因，查了很久。

**3. 状态是不是真的**

`Status() (started, vpn bool)` 必须是真实状态：

- `tunnelHost`：`vpn := h.vpnActive != nil && h.vpnActive()`
- `desktopHost`：`core.status()` → `(proxyActive, runtimeVPN)`

绝对不能硬编码 `true`。曾经的实现恒返回 `true,true`，导致「关代理但保留内核」时 App 仍显示 VPN 开着，首页还会转圈。

**4. 这个能力所有平台都有吗**

| 能力 | Android | iOS | 桌面 |
| --- | --- | --- | --- |
| `establish()` 拿 fd | 有（VpnService） | 用 socketpair | 无 |
| `protect(fd)` | 有，必须调，否则回环 | 不适用 | 不适用 |
| 自己建 TUN | 否（`cmfa` tag 让 sing-tun 接管 fd） | 否 | 是 |
| 前台通知 / 流量展示 | 有 | 无 | 菜单栏 |

共享代码里不要假设 fd 存在，也不要假设 `protect` 可用。`traffic.go` 这类"看起来很通用"的文件，实际只有 Android 有消费者。

**5. IPC 路径和长度**

`SocketPath()` 处理了两件事：Windows 走命名管道，Darwin 的 `sun_path` 只有 100 字节（iOS App Group 前缀很长时会往上挪一级）。新增 socket 时复用这个函数，别自己拼路径。

## 三、平台专属文件

| 文件 | 标签 | 作用 |
| --- | --- | --- |
| `jni_android.go` / `jni_android.c` | `android` | JNI 桥：start / prepare / startTun / stop / stopTun / 流量回调 |
| `internal/clashservice/clashService_darwin.go` | `darwin` | launchd 入口、SIGTERM |
| `internal/clashservice/clashService_linux.go` | `linux` | systemd 入口 |
| `internal/clashservice/clashService_windows.go` | `windows` | Windows 服务入口 |
| `internal/clashservice/clashService_unix.go` | `darwin \|\| linux` | Unix socket 监听 |
| `internal/clashservice/peercred_darwin.go` | `darwin` | 对端 UID 校验（`LOCAL_PEERCRED`） |
| `internal/clashservice/peercred_linux.go` | `linux` | 对端 UID 校验（`SO_PEERCRED`） |
| `main.go`、`traffic.go`、`clashService.go` | 无标签 | 共享；`main.go` 里仍有 iOS/Android 的运行时分支，改前先 grep 注释 |

## 四、构建与缓存

| 目标 | 由谁构建 | 产物 |
| --- | --- | --- |
| Android `.so` | `packages/clash_core/hook` → `lib/build_clash.dart` | `c-shared`，tags `with_gvisor,cmfa`，CC 为 NDK clang `--target=aarch64-linux-android<api>` |
| iOS | 不在本仓库构建 | device-only archive，PacketTunnel 链接 |
| 桌面 daemon | `packages/clash_service/hook` → `bin/clashyService` | DataAsset 打包进 App，安装时复制到 `/Library/Application Support/Clashy/bin/`（macOS） |

**改了 Go 一定要 `flutter clean`**。hook 的依赖判定不认内容变化，会复用上一次编译的二进制。表现是：源码明明改了，装到设备/桌面行为没变，日志也对不上。

本地快速校验（不需要 Flutter）：

```sh
cd packages/clash_core/core
go vet ./...
go build -buildmode=c-shared -tags with_gvisor -o /tmp/libclash_check.dylib .
go test ./internal/clashservice/
```

## 五、验证矩阵

| 平台 | 怎么验 |
| --- | --- |
| Android | `adb install -r`（保留数据），`adb logcat -s ClashVpnService:* flutter:*`，`adb shell ip -o link \| grep tun0` |
| macOS | 重启 App 让 daemon 重装，`curl --unix-socket /tmp/clashy/clash_service.sock http://localhost/clash/status`，`ifconfig \| grep utun` |
| Linux | `systemctl restart clashyService`，同样的 curl |
| Windows | `sc query`，管道用 `\\.\pipe\clashy\clash_service.pipe` |

流式接口要单独确认：`curl -N` 能持续收到行，而不只是第一帧。

## 六、已知坑

1. **hook 缓存**：见上，`flutter clean` 是唯一可靠手段。
2. **R8 混淆**：Dart 通过 JNI 按名字解析的 Kotlin 类（pigeon 的 `VpnApiRegistrar`、`FlutterError`，以及插件入口 `ClashServiceAndroidPlugin`），必须在 `android/app/proguard-rules.pro` 里 keep。被混淆后 JNI 找不到类，代码通常静默降级，很难发现。
3. **Android 的进程边界**：Go 和 Kotlin 同在 `:vpn` 进程，所以 Kotlin 可以直接 JNI 调 Go；但 Flutter 在 main 进程，跨进程只能靠 Binder（`ResultReceiver`）或 cs.sock。别想当然地传对象。
4. **cs.sock 存在 ≠ VPN 开着**：关代理后内核和 socket 都还在。判断 TUN 状态只能看 `Status().vpn`。
5. **daemon 是 root，App 不是**：daemon 里能做的不代表 App 层能直接做，权限相关的逻辑留在 daemon。
6. **daemon 升级要动版本号**：`serviceVersion`（Go 常量）和 `packages/server/lib/server.dart` 的 `version` 共同决定 App 是否重装 daemon。只改 Go 行为不改版本，线上跑的还是旧二进制。两者一起 +1。

## 七、提交前 checklist

- [ ] 改动的文件有没有 build tag？在另外几个平台上编译过吗（至少 `go vet` 全平台交叉编译一次）
- [ ] `Host` 的两个实现都照顾到了吗
- [ ] 新路由在 `handleHTTP`（桌面）和 `ServeTunnel`（隧道）都挂了吗；流式接口是否绕开了 `Route` 信封
- [ ] `Status()` 返回的是真实状态，没有常量短路
- [ ] Android 的 `protect`、fd 生命周期没有泄漏（`stopTun` 要显式关 fd）
- [ ] 改了 Go：`flutter clean` + 重新打包；Android 用 `adb install -r`；桌面确认 daemon 版本号已提升
- [ ] 至少在一个移动端 + 一个桌面端实测，而不是只看单测
