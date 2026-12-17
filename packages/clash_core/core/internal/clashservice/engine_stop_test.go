package clashservice

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/tunnel"
)

// freePort picks a currently free local port so fixed test ports do not collide with other things.
func freePort(t *testing.T) int {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("reserve port: %v", err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	if err := listener.Close(); err != nil {
		t.Fatalf("release port: %v", err)
	}
	return port
}

// shortTempDir creates a temp dir with a short path: controller unix socket paths have a 104-byte limit,
// and t.TempDir() is often too long on macOS, making the controller unable to listen at all.
func shortTempDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "clashyTest")
	if err != nil {
		t.Fatalf("create temp dir: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func proxyDialable(port int) error {
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 300*time.Millisecond)
	if err != nil {
		return err
	}
	return conn.Close()
}

// TestStopEngineClosesInbound covers 'proxy ports still listening after stop()': mihomo's
// executor.Shutdown only closes TUN (listener.Cleanup only closes the tun listener), and its CLI
// relies on process exit to close inbounds; the desktop service is long-lived and must close them itself.
func TestStopEngineClosesInbound(t *testing.T) {
	dir := shortTempDir(t)
	port := freePort(t)
	config := fmt.Sprintf(`mixed-port: %d
mode: rule
log-level: warning
external-controller-unix: %s
dns:
  enable: false
proxies: []
rules:
  - MATCH,DIRECT
`, port, filepath.Join(dir, "api.sock"))
	if err := os.WriteFile(filepath.Join(dir, configFileName), []byte(config), 0o644); err != nil {
		t.Fatalf("write config: %v", err)
	}

	start := func(stage string) {
		t.Helper()
		if err := startEngine(dir, false); err != nil {
			t.Fatalf("%s: %v", stage, err)
		}
		if err := proxyDialable(port); err != nil {
			t.Fatalf("after %s, %d port is not listening: %v", stage, port, err)
		}
	}
	stop := func(stage string) {
		t.Helper()
		if err := stopEngine(); err != nil {
			t.Fatalf("%s: %v", stage, err)
		}
		if err := proxyDialable(port); err == nil {
			t.Fatalf("after %s, %d port is still listening", stage, port)
		}
	}

	// start -> stop, then start -> stop again: the second round also verifies closed listeners can be rebuilt.
	start("start")
	stop("stop")
	start("restart")
	stop("stop")
}

// TestCloseInboundListenersStopsPorts covers the mobile path: libclash's C API stop()
// runs executor.Shutdown + listener.Cleanup + CloseInboundListeners, sharing the close logic with desktop;
// here we run through that exact order.
func TestCloseInboundListenersStopsPorts(t *testing.T) {
	dir := shortTempDir(t)
	port := freePort(t)
	config := fmt.Sprintf(`mixed-port: %d
mode: rule
log-level: warning
external-controller-unix: %s
dns:
  enable: false
proxies: []
rules:
  - MATCH,DIRECT
`, port, filepath.Join(dir, "api.sock"))
	if err := os.WriteFile(filepath.Join(dir, configFileName), []byte(config), 0o644); err != nil {
		t.Fatalf("write config: %v", err)
	}
	if err := startEngine(dir, false); err != nil {
		t.Fatalf("start: %v", err)
	}
	if err := proxyDialable(port); err != nil {
		t.Fatalf("after start, %d port is not listening: %v", port, err)
	}
	apiAnswers(t, filepath.Join(dir, "api.sock"))

	// Mobile stopTun() (stop proxy) order: remove TUN + suspend + close inbound listeners;
	// the core is not shut down, and the controller API must still answer.
	listener.ReCreateTun(LC.Tun{}, tunnel.Tunnel)
	tunnel.OnSuspend()
	CloseInboundListeners()

	if err := proxyDialable(port); err == nil {
		t.Fatalf("after mobile stopTun, %d port is still listening", port)
	}
	apiAnswers(t, filepath.Join(dir, "api.sock"))

	// Full sequence of mobile stop() (shut down the core entirely).
	executor.Shutdown()
	listener.Cleanup()
	CloseInboundListeners()

	if err := proxyDialable(port); err == nil {
		t.Fatalf("after mobile stop, %d port is still listening", port)
	}
	_ = stopEngine()
}

// apiAnswers queries /configs over the controller unix socket to confirm the core API is alive.
func apiAnswers(t *testing.T, socketPath string) {
	t.Helper()
	client := &http.Client{
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, network string, addr string) (net.Conn, error) {
				var dialer net.Dialer
				return dialer.DialContext(ctx, "unix", socketPath)
			},
		},
		Timeout: 2 * time.Second,
	}
	resp, err := client.Get("http://unix/configs")
	if err != nil {
		t.Fatalf("controller API unavailable: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("controller API returned %d", resp.StatusCode)
	}
}

// TestDisableProxyKeepsCoreAlive covers the new semantics: stopping the proxy (stop) only removes TUN and inbound listeners;
// the core and controller stay alive, APIs like /proxies remain available, and ports listen again when the proxy is restarted.
func TestDisableProxyKeepsCoreAlive(t *testing.T) {
	dir := shortTempDir(t)
	port := freePort(t)
	socketPath := filepath.Join(dir, "api.sock")
	config := fmt.Sprintf(`mixed-port: %d
mode: rule
log-level: warning
external-controller-unix: %s
dns:
  enable: false
proxies: []
rules:
  - MATCH,DIRECT
`, port, socketPath)
	if err := os.WriteFile(filepath.Join(dir, configFileName), []byte(config), 0o644); err != nil {
		t.Fatalf("write config: %v", err)
	}
	t.Cleanup(func() { _ = core.shutdown() })

	if err := core.run(dir, false); err != nil {
		t.Fatalf("start: %v", err)
	}
	if err := proxyDialable(port); err != nil {
		t.Fatalf("after start, %d port is not listening: %v", port, err)
	}
	apiAnswers(t, socketPath)

	if err := core.disableProxy(); err != nil {
		t.Fatalf("disableProxy: %v", err)
	}
	if err := proxyDialable(port); err == nil {
		t.Fatalf("after stopping the proxy, %d port is still listening", port)
	}
	// The core did not exit: the controller API still answers and the proxy list is still readable.
	apiAnswers(t, socketPath)

	if running, vpn := core.status(); running || vpn {
		t.Fatalf("after stopping the proxy status should be all false, got running=%v vpn=%v", running, vpn)
	}

	// Starting the proxy again uses runLocked's config replay branch.
	if err := core.run(dir, false); err != nil {
		t.Fatalf("restart: %v", err)
	}
	if err := proxyDialable(port); err != nil {
		t.Fatalf("after restarting the proxy, %d port is not listening: %v", port, err)
	}
	apiAnswers(t, socketPath)
}

// TestStartCoreStopVpnStop covers the new four-stage semantics:
// startCore (core up, ports not listening, API works) -> startVpn (ports start listening) ->
// stopVpn (ports closed, API still alive) -> stop (core and API end together).
func TestStartCoreStopVpnStop(t *testing.T) {
	dir := shortTempDir(t)
	port := freePort(t)
	socketPath := filepath.Join(dir, "api.sock")
	config := fmt.Sprintf(`mixed-port: %d
mode: rule
log-level: warning
external-controller-unix: %s
dns:
  enable: false
proxies: []
rules:
  - MATCH,DIRECT
`, port, socketPath)
	if err := os.WriteFile(filepath.Join(dir, configFileName), []byte(config), 0o644); err != nil {
		t.Fatalf("write config: %v", err)
	}
	t.Cleanup(func() { _ = core.shutdown() })

	// commitAPIState writes the desired state file; point it to a temp dir in tests to avoid touching /Library.
	core.statePath = filepath.Join(dir, "state.json")
	t.Cleanup(func() { core.statePath = "" })
	profile := map[string]any{"configDir": dir}

	// startCore: API works, ports not listening
	if res := startCoreProfile(profile); res.Code != 0 {
		t.Fatalf("startCore: %s", res.Msg)
	}
	apiAnswers(t, socketPath)
	if err := proxyDialable(port); err == nil {
		t.Fatalf("after startCore, %d port should not be listening", port)
	}
	// New GET /clash/core/status semantics: core running, proxy off.
	if !core.isStarted() {
		t.Fatalf("after startCore, core.isStarted() should be true")
	}

	// startVpn: ports start listening. Callers without a profile like the tray send an empty body,
	// and the server must reuse the persisted one — use an empty map here to verify that path.
	if res := startProfile(map[string]any{}, false); res.Code != 0 {
		t.Fatalf("startVpn(empty body): %s", res.Msg)
	}
	if err := proxyDialable(port); err != nil {
		t.Fatalf("after startVpn, %d port is not listening: %v", port, err)
	}

	// stopVpn: ports closed, API still alive
	if res := stopVpn(); res.Code != 0 {
		t.Fatalf("stopVpn: %s", res.Msg)
	}
	if err := proxyDialable(port); err == nil {
		t.Fatalf("after stopVpn, %d port is still listening", port)
	}
	apiAnswers(t, socketPath)

	// stopClash (/clash/core/stop): core and controller end together
	if res := stopClash(); res.Code != 0 {
		t.Fatalf("stop: %s", res.Msg)
	}
	if running, vpn := core.status(); running || vpn {
		t.Fatalf("after stop status should be all false, got running=%v vpn=%v", running, vpn)
	}
	if core.isStarted() {
		t.Fatalf("after stop, core.isStarted() should be false")
	}

	// The tray has no profile: clicking Start with an empty body after stop must still restart the core.
	if res := startProfile(map[string]any{}, false); res.Code != 0 {
		t.Fatalf("start(empty body) after stop: %s", res.Msg)
	}
	if err := proxyDialable(port); err != nil {
		t.Fatalf("after restarting past stop, %d port is not listening: %v", port, err)
	}
	_ = stopClash()
}

// TestStopRouteKeepsCoreAlive locks the new semantics of /clash/stop: it only stops the proxy (removes TUN,
// closes inbound ports); the core and controller keep running so /proxies still answers; stopping the core goes through /clash/core/stop.
func TestStopRouteKeepsCoreAlive(t *testing.T) {
	dir := shortTempDir(t)
	port := freePort(t)
	socketPath := filepath.Join(dir, "api.sock")
	config := fmt.Sprintf(`mixed-port: %d
mode: rule
log-level: warning
external-controller-unix: %s
dns:
  enable: false
proxies: []
rules:
  - MATCH,DIRECT
`, port, socketPath)
	if err := os.WriteFile(filepath.Join(dir, configFileName), []byte(config), 0o644); err != nil {
		t.Fatalf("write config: %v", err)
	}
	t.Cleanup(func() { _ = core.shutdown() })

	core.statePath = filepath.Join(dir, "state.json")
	t.Cleanup(func() { core.statePath = "" })
	profile := map[string]any{"configDir": dir}

	if res := startProfile(profile, false); res.Code != 0 {
		t.Fatalf("start: %s", res.Msg)
	}
	if err := proxyDialable(port); err != nil {
		t.Fatalf("after start, %d port is not listening: %v", port, err)
	}

	// /clash/stop: stop proxy only
	if res := (desktopHost{}).Stop(); res.Code != 0 {
		t.Fatalf("stop(stop proxy): %s", res.Msg)
	}
	if err := proxyDialable(port); err == nil {
		t.Fatalf("after stop, %d port is still listening", port)
	}
	apiAnswers(t, socketPath)
	if !core.isStarted() {
		t.Fatalf("after stop(stop proxy), the core should keep running")
	}
	if _, vpn := core.status(); vpn {
		t.Fatalf("after stop(stop proxy), TUN should be off")
	}

	// A subscription refresh while the proxy is off (applyRefreshedConfig replays config): the new config's
	// mixed-port must not reopen ports; stop's semantics must hold.
	if err := core.applyRefreshedConfig(dir); err != nil {
		t.Fatalf("applyRefreshedConfig: %v", err)
	}
	if err := proxyDialable(port); err == nil {
		t.Fatalf("after refreshing config, %d port was reopened", port)
	}
	apiAnswers(t, socketPath)
	if !core.isStarted() {
		t.Fatalf("refreshing config should not stop the core")
	}

	// The proxy can be started again while stopped
	if res := (desktopHost{}).StopVPN(); res.Code != 0 {
		t.Fatalf("stopVpn: %s", res.Msg)
	}
	if res := startProfile(map[string]any{}, false); res.Code != 0 {
		t.Fatalf("start after stop: %s", res.Msg)
	}
	if err := proxyDialable(port); err != nil {
		t.Fatalf("after starting again, %d port is not listening: %v", port, err)
	}

	// /clash/core/stop: stop the core
	if res := (desktopHost{}).StopCore(); res.Code != 0 {
		t.Fatalf("stopCore: %s", res.Msg)
	}
	if core.isStarted() {
		t.Fatalf("after stopCore, core.isStarted() should be false")
	}
}
