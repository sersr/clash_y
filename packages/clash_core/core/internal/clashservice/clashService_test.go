package clashservice

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func call(t *testing.T, method, path string) *httptest.ResponseRecorder {
	t.Helper()
	recorder := httptest.NewRecorder()
	handleHTTP(recorder, httptest.NewRequest(method, path, nil))
	return recorder
}

func TestRouteAnswersTheApp(t *testing.T) {
	if response := call(t, http.MethodGet, "/"); response.Code != http.StatusOK {
		t.Fatalf("GET / -> %d", response.Code)
	}
	if response := call(t, http.MethodGet, "/version"); response.Code != http.StatusOK {
		t.Fatalf("GET /version -> %d", response.Code)
	} else if !strings.Contains(response.Body.String(), serviceVersion) {
		t.Fatalf("version body = %s", response.Body.String())
	}
	if response := call(t, http.MethodGet, "/clash/status"); response.Code != http.StatusOK {
		t.Fatalf("GET /clash/status -> %d", response.Code)
	}
	// start/stop status query: false when the core is not running, but the request itself must succeed.
	if response := call(t, http.MethodGet, "/clash/core/status"); response.Code != http.StatusOK {
		t.Fatalf("GET /clash/core/status -> %d", response.Code)
	} else if !strings.Contains(response.Body.String(), "false") {
		t.Fatalf("core status body = %s", response.Body.String())
	}
}

func TestRouteRejectsWrongMethodAndUnknownPath(t *testing.T) {
	if response := call(t, http.MethodDelete, "/"); response.Code != http.StatusMethodNotAllowed {
		t.Fatalf("DELETE / -> %d", response.Code)
	}
	if response := call(t, http.MethodGet, "/nope"); response.Code != http.StatusNotFound {
		t.Fatalf("GET /nope -> %d", response.Code)
	}
}

func TestRouteHandlesEmptyProfileDir(t *testing.T) {
	// No core is running in this test, so the profile API falls back to the
	// request body's configDir; an empty one is a plain error, not a panic.
	if response := call(t, http.MethodGet, "/clash/schedule"); response.Code != http.StatusOK {
		t.Fatalf("GET /clash/schedule -> %d", response.Code)
	}
}

// bodyEnablesTun decides whether `/clash/vpn/start` also installs TUN: old callers without the field
// still get TUN; an explicit false is 'ports only'.
func TestBodyEnablesTun(t *testing.T) {
	cases := []struct {
		name string
		body any
		want bool
	}{
		{"no body", "", true},
		{"profile only", map[string]any{"configDir": "/tmp"}, true},
		{"tun false", map[string]any{"configDir": "/tmp", "tun": false}, false},
		{"tun true", map[string]any{"configDir": "/tmp", "tun": true}, true},
		{"tun not a bool", map[string]any{"tun": "false"}, true},
	}
	for _, c := range cases {
		if got := bodyEnablesTun(c.body); got != c.want {
			t.Errorf("%s: bodyEnablesTun() = %v, want %v", c.name, got, c.want)
		}
	}
}

// /clash/mode is the entry point for the tray and app: GET reports the core's current mode, POST switches in place. Without
// a core, POST must still record it — the app may change the mode before connecting, and the core aligns to it on start;
// dropping it would make the user's choice vanish.
func TestModeRoute(t *testing.T) {
	// This case makes the server record and persist the mode: the state file must point to a temp dir, not
	// newCoreRuntime()'s default machine-level path.
	core.statePath = filepath.Join(t.TempDir(), "state.json")
	t.Cleanup(func() {
		core.statePath = ""
		core.apiMode = ""
	})

	if response := call(t, http.MethodGet, "/clash/mode"); response.Code != http.StatusOK {
		t.Fatalf("GET /clash/mode -> %d", response.Code)
	} else if !strings.Contains(response.Body.String(), `"data":""`) {
		t.Fatalf("mode without a running core = %s", response.Body.String())
	}

	if response := call(t, http.MethodDelete, "/clash/mode"); response.Code != http.StatusMethodNotAllowed {
		t.Fatalf("DELETE /clash/mode -> %d", response.Code)
	}

	post := func(body string) *httptest.ResponseRecorder {
		recorder := httptest.NewRecorder()
		request := httptest.NewRequest(http.MethodPost, "/clash/mode", strings.NewReader(body))
		request.Header.Set("Content-Type", "application/json")
		handleHTTP(recorder, request)
		return recorder
	}

	if recorder := post(`{"mode":"direct"}`); recorder.Code != http.StatusOK ||
		!strings.Contains(recorder.Body.String(), `"code":0`) {
		t.Fatalf("POST /clash/mode without a core = %d %s", recorder.Code, recorder.Body.String())
	}
	if recorder := post(`{"mode":"bogus"}`); !strings.Contains(recorder.Body.String(), `"code":1001`) {
		t.Fatalf("POST /clash/mode bogus = %s", recorder.Body.String())
	}

	// The recorded mode must persist: after a service restart the core aligns to it.
	saved, err := os.ReadFile(core.statePath)
	if err != nil {
		t.Fatalf("read saved state: %v", err)
	}
	if !strings.Contains(string(saved), `"mode":"direct"`) {
		t.Fatalf("saved state = %s", saved)
	}
}
