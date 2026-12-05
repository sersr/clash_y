// Command clash_core exposes github.com/metacubex/mihomo as a C shared library.
//
// Build (Android):
//
//	CGO_ENABLED=1 GOOS=android GOARCH=arm64 CC=".../clang --target=aarch64-linux-android21" \
//	go build -buildmode=c-shared -trimpath -tags with_gvisor,cmfa -o libclash.so .
//
// The cmfa tag is required on Android: it makes sing-tun adopt the file
// descriptor of the app's VpnService instead of creating and routing its own
// tun device.
//
// Build (host, for local debugging):
//
//	go build -buildmode=c-shared -tags with_gvisor -o libclash.dylib .
//
// Exported C API - every function returns NULL on success, otherwise a newly
// allocated message that the caller must release with freeString():
//
//	char *start(const char *configDir);
//	char *startTun(const char *configDir, int fd);
//	char *prepare(const char *configDir);
//	char *stop(void);
//	void  freeString(char *s);
//
// mihomo does not export its internal startTun helper, but the listener level
// entry point it uses (listener.ReCreateTun) is public, so no patched mihomo
// build is required.
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"errors"
	"fmt"
	"net/netip"
	"path/filepath"
	"runtime"
	"sync"
	"sync/atomic"
	"syscall"
	"unsafe"

	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/hub"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/hub/route"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	mlog "github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"

	"mihomo-so/internal/clashservice"
	"mihomo-so/internal/geoensure"
	"mihomo-so/internal/profilerefresh"
)

// configFileName is the file mihomo reads from the -d home directory.
const configFileName = profilerefresh.ConfigFileName

// ruleGeneration 让「后台加载 rule-provider」的收尾能判断自己是否过期：期间
// 又发生了一次启动、停止或配置热更新时，旧任务不能把规则表写回去。
var ruleGeneration atomic.Int64

var (
	mu          sync.Mutex
	started     bool
	tunListener *sing_tun.Listener

	// tunAlive mirrors "the platform tunnel is up right now". It is the single
	// source of truth behind /clash/vpn/status: a socket-only answer would keep
	// reporting true after stopTun, and a persisted file keeps reporting true
	// after the process is killed.
	tunAlive atomic.Bool

	// proxyAlive mirrors "an inbound listener is up right now": true both when
	// TUN carries the traffic and when only mixed-port is listening. The app's
	// 「代理在跑」follows this, the VPN switch follows tunAlive, so a core that
	// only listens on a port reports proxy on / VPN off.
	proxyAlive atomic.Bool

	// tunFd is the descriptor handed to sing-tun by startTun. It is closed again
	// on stop/stopTun as a backstop: sing-tun does not reliably release a
	// descriptor it was handed (instead of opening one itself), and an fd left
	// open keeps the Android VPN interface — and its status bar icon — alive.
	tunFd = -1

	// profileAPI guards the profile service the tunnel process serves.
	profileMu  sync.Mutex
	profileAPI *clashservice.Server
)

// main is required by -buildmode=c-shared and never runs.
func main() {}

// start 起内核但不开代理：内核与控制器可用，入站端口不监听。
//
//export start
func start(configDir *C.char) *C.char {
	mu.Lock()
	defer mu.Unlock()

	enableEmbeddedConfigUpdates()
	if !started {
		resetTunListener()
	}

	// Serve the profile API before anything slow (geodata, parse), so the app
	// gets its control socket in milliseconds instead of waiting for the whole
	// configuration to load. startTun() does the same.
	serveProfileAPI(C.GoString(configDir))

	if err := setHomeDir(C.GoString(configDir)); err != nil {
		return cError(err)
	}
	ensureGeodata()

	if err := hub.Parse(nil); err != nil {
		// The socket is up before the config is loaded; a failed start must take
		// it down again, otherwise the app connects to an API whose core never
		// came up and reads that as "started".
		closeProfileAPI()
		return cError(fmt.Errorf("start core: %w", err))
	}

	started = true

	// 「起内核」不开代理：控制器 API 就绪即可，入站端口不监听、TUN 也不装。
	// 开代理走 startTun()，关代理走 stopTun()。
	clashservice.CloseInboundListeners()
	proxyAlive.Store(false)
	return nil
}

func resetTunListener() {
	// ReCreateTun serializes against config reloads and clears mihomo's cached
	// configuration without modifying the mihomo subproject.
	listener.ReCreateTun(LC.Tun{}, tunnel.Tunnel)
}

// closeTunFd closes the descriptor startTun handed to sing-tun. sing-tun is
// supposed to own it, but on Android it does not always release it on Close,
// and an open tun fd keeps the VpnService interface up: the VPN icon stays in
// the status bar and packets keep arriving on an interface nobody reads.
func closeTunFd() {
	if tunFd <= 0 {
		return
	}
	fd := tunFd
	tunFd = -1
	if err := syscall.Close(fd); err != nil {
		mlog.Debugln("close tun fd %d: %v", fd, err)
	}
}

// prepare downloads the GeoIP/GeoSite databases the configuration references
// and leaves the rest of the start to start()/startTun().
//
// Android calls it before the VpnService establishes its TUN: once that
// interface owns 0.0.0.0/0 every socket this process opens is routed into a
// tunnel no one is reading yet, so a download started afterwards only stalls
// until it fails. Preparing first keeps the download on the phone's normal
// network.
//
//export prepare
func prepare(configDir *C.char) *C.char {
	mu.Lock()
	defer mu.Unlock()

	enableEmbeddedConfigUpdates()

	if err := setHomeDir(C.GoString(configDir)); err != nil {
		return cError(err)
	}
	ensureGeodata()

	return nil
}

// startTun starts the core like start() but forces tun.enable to true, using
// the remaining TUN options declared in configDir/config.yaml.
//
// fd is the descriptor of the tun device that an Android VpnService already
// established. The core takes ownership of it and closes it on stop(), so hand
// over detachFd() instead of keeping a ParcelFileDescriptor open as well. Pass 0
// (or a negative value) when the core may create the device itself, in which
// case the file-descriptor from the config file is kept.
//
// Every call re-reads configDir/config.yaml and applies the full mihomo
// configuration, so ports, proxies, rules, controller and TUN are always
// up-to-date. The supplied fd is owned by mihomo after a successful call.
//
//export startTun
func startTun(configDir *C.char, fd C.int) (ret *C.char) {
	mu.Lock()
	defer mu.Unlock()

	// The platform tunnel already exists before this call: Android's
	// establish() took over routing and the system lists the VPN as on, even
	// while sing-tun is still coming up. Announce it right away — parsing the
	// config and building the stack cost a second or more on a cold start, and
	// waiting would make the app show "off" right after the user opens it.
	// Every error path below returns a message, which rolls this back.
	if fd > 0 {
		tunAlive.Store(true)
	}
	// 任何一步失败都要把两条状态一起退回：入站端口和 TUN 是同一次启动建的。
	defer func() {
		if ret != nil {
			tunAlive.Store(false)
			proxyAlive.Store(false)
		}
	}()

	enableEmbeddedConfigUpdates()
	// Serve the profile API before anything slow (geodata, parse, TUN), so the
	// app never has to guess when the socket appears. Both the VpnService start
	// (fd > 0) and the core-only start (fd == 0) get it from here.
	serveProfileAPI(C.GoString(configDir))

	if err := setHomeDir(C.GoString(configDir)); err != nil {
		return cError(err)
	}
	if fd <= 0 {
		// Without a VpnService interface the phone's own network is still
		// reachable, so the databases can be fetched here as well. With a
		// descriptor the caller is expected to have called prepare() first:
		// downloading now would only feed the tunnel.
		ensureGeodata()
	}

	cfg, err := executor.Parse()
	if err != nil {
		return cError(fmt.Errorf("parse config: %w", err))
	}

	if fd > 0 && (cfg.Controller == nil || cfg.Controller.ExternalControllerUnix == "") {
		return cError(errors.New("external-controller-unix is not configured in config.yaml; configDir may not have been loaded"))
	}

	// Recreate the whole runtime on every startTun call.
	if tunListener != nil {
		_ = tunListener.Close()
		tunListener = nil
	}
	if started {
		executor.Shutdown()
		started = false
	}

	// Let mihomo apply the complete config except TUN. TUN is created below
	// directly through sing_tun.New, exactly like FlClash does, so mixed/system
	// stacks can bind to the VpnService address and are not limited by hub's
	// route/listener bookkeeping.
	cfg.General.Tun.Enable = false
	// rule-provider 的 rule-set 解析在 Android 上要 5 秒左右（20 个 provider），
	// 启动时等它会把「打开代理」拖成好几秒。先按不含 rule-provider 的规则表
	// 把内核拉起来，端口立刻可用，再在后台 Initial 完把规则补回去。
	deferredRuleProviders := cfg.RuleProviders
	cfg.RuleProviders = nil
	hub.ApplyConfig(cfg)
	if len(deferredRuleProviders) > 0 {
		go initialRuleProvidersLater(
			ruleGeneration.Add(1),
			cfg.Rules,
			cfg.SubRules,
			deferredRuleProviders,
		)
	}

	if fd <= 0 {
		// 只开代理：ApplyConfig 已经把 mixed-port 等入站端口拉起来了，TUN 不装。
		started = true
		tunAlive.Store(false)
		proxyAlive.Store(true)
		stopTrafficReport()
		return nil
	}

	options := buildFdTunOptions(cfg, int(fd), runtime.GOOS)
	listener, err := sing_tun.New(options, tunnel.Tunnel)
	if err != nil {
		executor.Shutdown()
		tunAlive.Store(false)
		stopTrafficReport()
		return cError(fmt.Errorf("start tun: %w", err))
	}

	tunFd = int(fd)
	tunListener = listener
	started = true
	proxyAlive.Store(true)
	startTrafficReport()

	// The API started above keeps refreshing the subscription while the app is
	// suspended, and it also applies the refreshed config to this TUN.
	return nil
}

// initialRuleProvidersLater 在后台初始化被推迟的 rule-provider，完成后再把
// 完整规则表写回 tunnel。gen 与 ruleGeneration 不符时说明配置已经换过，丢弃。
func initialRuleProvidersLater(
	gen int64,
	rules []constant.Rule,
	subRules map[string][]constant.Rule,
	providers map[string]P.RuleProvider,
) {
	sem := make(chan struct{}, 4)
	var wg sync.WaitGroup
	for _, p := range providers {
		p := p
		wg.Add(1)
		sem <- struct{}{}
		go func() {
			defer func() { <-sem; wg.Done() }()
			if err := p.Initial(); err != nil {
				mlog.Errorln("initial rule provider %s error: %v", p.Name(), err)
			}
		}()
	}
	wg.Wait()

	if ruleGeneration.Load() != gen {
		return
	}
	tunnel.UpdateRules(rules, subRules, providers)
}

func buildFdTunOptions(cfg *config.Config, fd int, goos string) LC.Tun {
	stack := cfg.General.Tun.Stack
	if stack.String() == "unknown" {
		stack = constant.TunGvisor
	}

	dnsHijack := []string{"172.19.0.2:53"}
	mtu := uint32(9000)
	if goos == "ios" {
		mtu = 1500
	}

	device := cfg.General.Tun.Device
	if device == "" {
		device = "clashy"
	}

	// iOS keeps the profile's automatic interface detection; a VpnService
	// supplied descriptor does not, since the system owns routing there.
	autoDetect := goos == "ios" && cfg.General.Tun.AutoDetectInterface

	options := LC.Tun{
		Enable:              true,
		Device:              device,
		Stack:               stack,
		DNSHijack:           dnsHijack,
		AutoRoute:           false,
		AutoDetectInterface: autoDetect,
		Inet4Address: []netip.Prefix{
			netip.MustParsePrefix("172.19.0.1/30"),
		},
		Inet6Address: []netip.Prefix{
			netip.MustParsePrefix("fdfe:dcba:9876::1/126"),
		},
		MTU:            mtu,
		FileDescriptor: fd,
	}

	// recvmsgx/sendmsgx are utun-only extensions. Applying them to the
	// socketpair an iOS Packet Tunnel supplies makes sing-tun issue
	// UTUN_OPT_MAX_PENDING_PACKETS on a non-utun descriptor, which fails and
	// aborts the whole start. Ignore the profile's value on iOS.
	if goos != "ios" {
		options.RecvMsgX = cfg.General.Tun.RecvMsgX
		options.SendMsgX = cfg.General.Tun.SendMsgX
	}

	return options
}

// applyTunOptions forces TUN on. A positive fd makes sing-tun adopt that
// descriptor, which is how a VpnService supplied interface is used: sing-tun
// then leaves addresses, routes and rules to the system that created it.
func applyTunOptions(cfg *config.Config, fd int) {
	cfg.General.Tun.Enable = true

	// Android VpnService owns routing and interface selection. Disabling these
	// avoids sing-tun's Android netlink monitor, which is unavailable to normal
	// Android apps and otherwise makes TUN creation fail.
	cfg.General.Tun.AutoRoute = false
	cfg.General.Tun.AutoDetectInterface = false
	cfg.General.Tun.MTU = 1500
	cfg.General.Tun.Inet4Address = []netip.Prefix{
		netip.MustParsePrefix("172.19.0.1/30"),
	}
	cfg.General.Tun.Inet6Address = []netip.Prefix{
		netip.MustParsePrefix("fdfe:dcba:9876::1/126"),
	}
	cfg.General.Tun.DNSHijack = []string{"0.0.0.0:53"}

	if fd > 0 {
		cfg.General.Tun.FileDescriptor = fd
	}
}

// stop shuts the core down and closes every listener, including TUN.
//
//export stop
func stop() *C.char {
	// Stop the profile API first: it applies config to the core, which must not
	// run while mu is held.
	closeProfileAPI()

	mu.Lock()
	defer mu.Unlock()

	ruleGeneration.Add(1)
	if tunListener != nil {
		_ = tunListener.Close()
		tunListener = nil
	}
	closeTunFd()
	tunAlive.Store(false)
	proxyAlive.Store(false)
	stopTrafficReport()

	if started {
		executor.Shutdown()
		started = false
	}

	listener.Cleanup()
	// executor.Shutdown 只关 TUN，Android/iOS 的 app 进程是常驻的，
	// 不显式关入站监听的话 stop 之后 mixed 端口仍然对外监听。
	clashservice.CloseInboundListeners()
	started = false
	return nil
}

// stopTun disables the proxy but keeps the core alive: TUN is removed and every
// inbound listener (mixed/http/socks/... and dns.listen) is closed, while the
// core and its controller API stay up so /proxies and friends keep answering.
// A later start()/startTun() re-applies the config and the ports come back.
// Android/iOS 用 stopTun() 表达「关闭代理」；stop() 才真正结束内核。
//
//export stopTun
func stopTun() *C.char {
	mu.Lock()
	defer mu.Unlock()

	ruleGeneration.Add(1)

	// 必须显式关闭这个 listener：它由本文件用 sing_tun.New 直接创建，没有登记到
	// mihomo 的 tunLister 上，resetTunListener() 的 ReCreateTun 认不出它（配置
	// 相等时直接 return）。只调 ReCreateTun 的话 dup 出去的 tun fd 一直开着，
	// 系统的 VPN 图标不消失，TUN 还在往里灌 DNS——Android 上表现为「关闭代理
	// 后仍然有流量、状态栏还挂着 VPN」。
	if tunListener != nil {
		if err := tunListener.Close(); err != nil {
			mlog.Warnln("close tun: %v", err)
		}
		tunListener = nil
	}
	closeTunFd()
	resetTunListener()
	tunAlive.Store(false)
	proxyAlive.Store(false)
	stopTrafficReport()
	tunnel.OnSuspend()
	// executor.Shutdown 只关 TUN，进程常驻时不显式关入站监听的话，关掉代理
	// 之后 mixed 端口仍然对外监听，别的 app 直接把该端口当代理就能用。
	clashservice.CloseInboundListeners()
	return nil
}

// applyConfigFile loads config.yaml into the running core after a refresh.
//
// The TUN listener startTun created keeps the descriptor the tunnel owns, so
// applying the config without TUN does not touch it.
func applyConfigFile(configDir string) error {
	if configDir == "" {
		return errors.New("config dir is empty")
	}

	// Parsing a config rewrites mihomo's process-wide state, so it must not run
	// while start/stop are rebuilding the core.
	mu.Lock()
	defer mu.Unlock()
	if err := setHomeDir(configDir); err != nil {
		return err
	}
	cfg, err := executor.Parse()
	if err != nil {
		return fmt.Errorf("parse config: %w", err)
	}
	cfg.General.Tun.Enable = false
	// rule-provider 的 rule-set 解析在 Android 上要 5 秒左右（20 个 provider），
	// 启动时等它会把「打开代理」拖成好几秒。先按不含 rule-provider 的规则表
	// 把内核拉起来，端口立刻可用，再在后台 Initial 完把规则补回去。
	deferredRuleProviders := cfg.RuleProviders
	cfg.RuleProviders = nil
	hub.ApplyConfig(cfg)
	if len(deferredRuleProviders) > 0 {
		go initialRuleProvidersLater(
			ruleGeneration.Add(1),
			cfg.Rules,
			cfg.SubRules,
			deferredRuleProviders,
		)
	}
	// 代理关着的时候（stopTun 之后）热更新配置：ApplyConfig 会把 mixed-port 等
	// 入站端口重新拉起来，端口就对外开着而 /clash/status 报 false。补一次关闭，
	// 保持「关着就是关着」。
	if !proxyAlive.Load() {
		clashservice.CloseInboundListeners()
	}
	return nil
}

func serveProfileAPI(configDir string) {
	if configDir == "" {
		return
	}
	profileMu.Lock()
	defer profileMu.Unlock()
	if profileAPI != nil && profileAPI.Dir() == configDir {
		return
	}
	// Close directly instead of through closeProfileAPI: that helper locks
	// profileMu again, and a second Lock on the same mutex deadlocks. This hung
	// every mobile start before the socket was ever created.
	if profileAPI != nil {
		profileAPI.Close()
		profileAPI = nil
	}
	server, err := clashservice.ServeTunnel(configDir, applyConfigFile, func() bool {
		return proxyAlive.Load()
	}, func() bool {
		return tunAlive.Load()
	})
	if err != nil {
		// Silence here hid a socket that never appeared: the app then only saw
		// ENOENT on cs.sock. Keep the error visible in the core log instead.
		mlog.Errorln("serve profile API in %s: %v", configDir, err)
		return
	}
	profileAPI = server
}

func closeProfileAPI() {
	profileMu.Lock()
	defer profileMu.Unlock()
	if profileAPI == nil {
		return
	}
	profileAPI.Close()
	profileAPI = nil
}

// freeString releases a string returned by this library.
//
//export freeString
func freeString(s *C.char) {
	if s == nil {
		return
	}
	C.free(unsafe.Pointer(s))
}

// enableEmbeddedConfigUpdates re-enables the REST config update endpoints that
// mihomo disables by default on Android (cmfa). The Android client keeps the
// current TUN file descriptor in the config it sends to PUT /configs, so the
// listener sees an unchanged TUN configuration and does not recreate/close it.
func enableEmbeddedConfigUpdates() {
	route.SetEmbedMode(false)
}

// setHomeDir points mihomo at configDir and prepares config.yaml, the same way
// the CLI does for its -d flag.
func setHomeDir(configDir string) error {
	if configDir == "" {
		return errors.New("config dir is empty")
	}

	abs, err := filepath.Abs(configDir)
	if err != nil {
		return fmt.Errorf("resolve config dir: %w", err)
	}

	constant.SetHomeDir(abs)
	constant.SetConfig(filepath.Join(abs, configFileName))

	if err := config.Init(abs); err != nil {
		return fmt.Errorf("init config dir: %w", err)
	}

	return nil
}

// ensureGeodata fetches the GeoIP/GeoSite databases the current configuration
// references. mihomo downloads them lazily while parsing rules and aborts the
// parse when a download fails, so a flaky CDN would otherwise take the whole
// start down. Callers must have pointed mihomo at its home directory first.
func ensureGeodata() {
	geoensure.Ensure(filepath.Join(constant.Path.HomeDir(), configFileName))
}

// cError converts a Go error into a heap allocated C string.
func cError(err error) *C.char {
	if err == nil {
		return nil
	}
	return C.CString(err.Error())
}
