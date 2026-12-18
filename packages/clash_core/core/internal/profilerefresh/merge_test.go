package profilerefresh

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

// completeAppConfig carries every app-owned key _updateProfileData writes.
const completeAppConfig = `external-controller-unix: /tmp/clashy.sock
log-level: info
mixed-port: 7890
mode: global
ipv6: false
allow-lan: false
geox-url:
    geoip: https://cdn.example.com/geoip.dat
tun:
    enable: true
    stack: gvisor
dns:
    enable: true
    nameserver:
        - 223.5.5.5
`

func TestApplyConfigOverridesKeepsAppOwnedKeys(t *testing.T) {
	downloaded := `mixed-port: 9999
mode: rule
proxies:
  - name: node
    type: direct
`
	merged, err := applyOverrides(downloaded, completeAppConfig)
	if err != nil {
		t.Fatalf("applyOverrides: %v", err)
	}

	var result map[string]any
	if err := yaml.Unmarshal([]byte(merged), &result); err != nil {
		t.Fatalf("merged config is not YAML: %v\n%s", err, merged)
	}

	if result["mixed-port"] != 7890 {
		t.Fatalf("mixed-port was not kept from the app config: %v", result["mixed-port"])
	}
	if result["mode"] != "global" {
		t.Fatalf("mode was not kept from the app config: %v", result["mode"])
	}
	if _, ok := result["proxies"]; !ok {
		t.Fatalf("subscription proxies were dropped:\n%s", merged)
	}
	tun, ok := result["tun"].(map[string]any)
	if !ok || tun["enable"] != true {
		t.Fatalf("tun section was not kept from the app config: %v", result["tun"])
	}
}

// Every app-owned key _updateProfileData writes must exist in the current
// config; a config missing one fails instead of being refreshed without it.
func TestApplyConfigOverridesRequiresAppOwnedKeys(t *testing.T) {
	downloaded := "mode: rule\nproxies: []\n"
	for _, key := range requiredOverrideKeys {
		t.Run(key, func(t *testing.T) {
			current := withoutTopLevelKey(t, completeAppConfig, key)
			if _, err := applyOverrides(downloaded, current); err == nil {
				t.Fatalf("missing %s was accepted", key)
			}
		})
	}
	if _, err := applyOverrides(downloaded, withoutTopLevelKey(t, completeAppConfig, "external-controller-unix")); err == nil {
		t.Fatal("missing controller key was accepted")
	}
	// The Windows controller key alone is a complete config.
	if _, err := applyOverrides(downloaded, "external-controller-pipe: \\\\.\\pipe\\clashy\nlog-level: info\nmixed-port: 7890\nmode: global\nipv6: false\nallow-lan: false\ngeox-url: {}\ntun: {enable: false}\ndns: {enable: true}\n"); err != nil {
		t.Fatalf("windows controller key was rejected: %v", err)
	}
}

func withoutTopLevelKey(t *testing.T, config string, key string) string {
	t.Helper()
	var document yaml.Node
	if err := yaml.Unmarshal([]byte(config), &document); err != nil {
		t.Fatalf("parse config: %v", err)
	}
	mapping := documentMapping(&document)
	if mapping == nil {
		t.Fatal("config is not a mapping")
	}
	for index := 0; index+1 < len(mapping.Content); index += 2 {
		if mapping.Content[index].Value == key {
			mapping.Content = append(mapping.Content[:index], mapping.Content[index+2:]...)
			break
		}
	}
	payload, err := yaml.Marshal(&document)
	if err != nil {
		t.Fatalf("encode config: %v", err)
	}
	return string(payload)
}

func TestApplyConfigOverridesRejectsNonMapSubscription(t *testing.T) {
	if _, err := applyOverrides("- just\n- a list\n", completeAppConfig); err == nil {
		t.Fatal("expected an error for a subscription that is not a YAML map")
	}
}

func TestApplyConfigOverridesRejectsUnparsableCurrentConfig(t *testing.T) {
	if _, err := applyOverrides("mode: rule\n", "\tmode: [unclosed\n"); err == nil {
		t.Fatal("expected an error for an unparsable current config")
	}
}

func TestRefreshFileKeepsOriginalOnFailure(t *testing.T) {
	const original = completeAppConfig + "proxies:\n    - name: old\n      type: ss\n"
	dir := t.TempDir()
	path := filepath.Join(dir, ConfigFileName)
	if err := os.WriteFile(path, []byte(original), 0o644); err != nil {
		t.Fatalf("write config: %v", err)
	}

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("proxies:\n    - name: new\n      type: ss\n"))
	}))
	defer server.Close()

	// A script failure must abort the refresh before the file is replaced.
	script := `function main() { throw new Error("boom"); }`
	if err := RefreshFile(dir, server.URL, script); err == nil {
		t.Fatal("expected a refresh failure")
	}
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read config: %v", err)
	}
	if string(got) != original {
		t.Fatalf("failed refresh overwrote config.yaml:\n%s", got)
	}
	if _, err := os.Stat(path + ".bak"); err == nil {
		t.Fatalf("failed refresh wrote a backup file")
	}
	if strings.TrimSpace(string(got)) == "" {
		t.Fatal("config was emptied")
	}
}
