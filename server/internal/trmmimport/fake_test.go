package trmmimport

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
)

// fakeTRMM is a stand-in for TacticalRMM 1.6.1's API on a local TLS listener:
// every test talks to it and to nothing else. Its answers are written from
// 1.6.1's serializers with invented data.
const fakeKey = "FAKEKEY0123456789ABCDEFGHIJKLMNO" //nolint:gosec // a test key for the stand-in

// fakeAddress is the address the tests give; the dial hook sends every
// connection to the local listener, whose certificate names example.com.
const fakeAddress = "https://example.com"

type scriptCall struct {
	AgentID string
	Body    scriptRequest
	Raw     string
}

type fakeTRMM struct {
	t   *testing.T
	srv *httptest.Server

	mu      sync.Mutex
	version string
	clients []map[string]any
	sites   []map[string]any
	agents  map[int64][]map[string]any
	details map[string]map[string]any
	calls   []string
	keys    []string
	scripts []scriptCall
	// answer is the script's answer for an agent; nil answers installed.
	answer func(agentID string, body scriptRequest) (int, any)
	// status overrides the answer to a request target.
	status map[string]int
	// hold blocks every script call until it is closed (or receives).
	hold        chan struct{}
	inFlight    int
	maxInFlight int
}

func newFakeTRMM(t *testing.T) *fakeTRMM {
	t.Helper()
	f := &fakeTRMM{t: t, version: "1.6.1", agents: map[int64][]map[string]any{}, details: map[string]map[string]any{}, status: map[string]int{}}
	f.srv = httptest.NewUnstartedServer(http.HandlerFunc(f.serve))
	// The handshakes a test refuses on purpose are not news.
	f.srv.Config.ErrorLog = log.New(io.Discard, "", 0)
	f.srv.StartTLS()
	t.Cleanup(f.srv.Close)
	return f
}

// dial sends every connection to the listener, whatever the name.
func (f *fakeTRMM) dial(ctx context.Context, network, _ string) (net.Conn, error) {
	var d net.Dialer
	return d.DialContext(ctx, network, f.srv.Listener.Addr().String())
}

func (f *fakeTRMM) roots() *x509.CertPool {
	p := x509.NewCertPool()
	p.AddCert(f.srv.Certificate())
	return p
}

func (f *fakeTRMM) client(t *testing.T, key string) *Client {
	t.Helper()
	cl, err := newClient(clientConfig{address: fakeAddress, key: key, env: addrpolicy.Env{}, dial: f.dial, roots: f.roots()})
	if err != nil {
		t.Fatal(err)
	}
	return cl
}

func (f *fakeTRMM) callList() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.calls...)
}

func (f *fakeTRMM) scriptCalls() []scriptCall {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]scriptCall(nil), f.scripts...)
}

func (f *fakeTRMM) write(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func (f *fakeTRMM) serve(w http.ResponseWriter, r *http.Request) {
	target := r.URL.RequestURI()
	f.mu.Lock()
	f.calls = append(f.calls, r.Method+" "+target)
	f.keys = append(f.keys, r.Header.Get(HeaderAPIKey))
	status, override := f.status[target]
	f.mu.Unlock()
	if r.Header.Get(HeaderAPIKey) != fakeKey {
		f.write(w, http.StatusUnauthorized, map[string]string{"detail": "Invalid API key"})
		return
	}
	if override {
		if status >= 300 && status < 400 {
			http.Redirect(w, r, "https://example.com/elsewhere/", status)
			return
		}
		f.write(w, status, map[string]string{"detail": "overridden"})
		return
	}
	path := r.URL.Path
	switch {
	case r.Method == http.MethodGet && path == "/core/dashinfo/":
		f.mu.Lock()
		v := f.version
		f.mu.Unlock()
		f.write(w, http.StatusOK, map[string]any{"trmm_version": v, "latest_trmm_ver": "1.6.1", "dark_mode": true, "show_community_scripts": true,
			"dbl_click_action": "editagent", "default_agent_tbl_tab": "mixed", "url_action": nil, "client_tree_sort": "alphafail",
			"client_tree_splitter": 11, "loading_bar_color": "red", "clear_search_when_switching": true, "hosted": false})
	case r.Method == http.MethodGet && path == "/clients/":
		f.mu.Lock()
		v := f.clients
		f.mu.Unlock()
		f.write(w, http.StatusOK, v)
	case r.Method == http.MethodGet && path == "/clients/sites/":
		f.mu.Lock()
		v := f.sites
		f.mu.Unlock()
		f.write(w, http.StatusOK, v)
	case r.Method == http.MethodGet && path == "/agents/" && r.URL.Query().Get("detail") == "true":
		site, _ := strconv.ParseInt(r.URL.Query().Get("site"), 10, 64)
		f.mu.Lock()
		v := f.agents[site]
		f.mu.Unlock()
		if v == nil {
			v = []map[string]any{}
		}
		f.write(w, http.StatusOK, v)
	case r.Method == http.MethodGet && strings.HasPrefix(path, "/agents/") && strings.Count(path, "/") == 3:
		id := strings.TrimSuffix(strings.TrimPrefix(path, "/agents/"), "/")
		f.mu.Lock()
		d, ok := f.details[id]
		f.mu.Unlock()
		if !ok {
			f.write(w, http.StatusNotFound, map[string]string{"detail": "Not found."})
			return
		}
		f.write(w, http.StatusOK, d)
	case r.Method == http.MethodPost && strings.HasPrefix(path, "/scripts/") && strings.HasSuffix(path, "/test/"):
		id := strings.TrimSuffix(strings.TrimPrefix(path, "/scripts/"), "/test/")
		raw, _ := io.ReadAll(r.Body)
		var body scriptRequest
		_ = json.Unmarshal(raw, &body)
		f.mu.Lock()
		f.scripts = append(f.scripts, scriptCall{AgentID: id, Body: body, Raw: string(raw)})
		f.inFlight++
		if f.inFlight > f.maxInFlight {
			f.maxInFlight = f.inFlight
		}
		hold, answer := f.hold, f.answer
		f.mu.Unlock()
		if hold != nil {
			select {
			case <-hold:
			case <-r.Context().Done():
			}
		}
		code, v := http.StatusOK, any(map[string]any{"stdout": "EasyRMM agent installed.\n", "stderr": "", "retcode": 0, "execution_time": "12.5000", "id": 1})
		if answer != nil {
			code, v = answer(id, body)
		}
		f.mu.Lock()
		f.inFlight--
		f.mu.Unlock()
		f.write(w, code, v)
	default:
		f.t.Errorf("the fake TRMM was sent a call outside the list: %s %s", r.Method, target)
		f.write(w, http.StatusTeapot, map[string]string{"detail": "not a call EasyRMM makes"})
	}
}

// fixtures: one client with two sites, and the computers of each.

func agentID(n int) string {
	return "Agent" + strings.Repeat("x", 30) + strconv.Itoa(1000+n)
}

func listAgent(n int, host, site, client, plat, goarch, osText, status, serial, monType string) map[string]any {
	return map[string]any{
		"agent_id": agentID(n), "hostname": host, "site_name": site, "client_name": client, "monitoring_type": monType,
		"description": "", "needs_reboot": false, "pending_actions_count": 0, "status": status, "overdue_text_alert": false,
		"overdue_email_alert": false, "overdue_dashboard_alert": false, "last_seen": "2026-12-20T10:15:00.123456Z",
		"boot_time": 1.7e9, "checks": map[string]any{"total": 0, "passing": 0, "failing": 0, "warning": 0, "info": 0, "has_failing_checks": false},
		"maintenance_mode": false, "logged_username": "user", "italic": false, "policy": nil, "block_policy_inheritance": false,
		"plat": plat, "goarch": goarch, "has_patches_pending": false, "version": "2.8.0", "operating_system": osText,
		"public_ip": "198.51.100.7", "cpu_model": []string{"Intel(R) Core(TM) i5"}, "graphics": "Intel UHD", "local_ips": "10.1.2.3",
		"make_model": "Contoso PC", "physical_disks": []string{"Disk 0"}, "custom_fields": []any{}, "serial_number": serial,
	}
}

func detailOf(a map[string]any, site int64, tz string, patch map[string]any) map[string]any {
	d := map[string]any{}
	for k, v := range a {
		d[k] = v
	}
	d["site"] = site
	d["client"] = a["client_name"]
	d["timezone"] = tz
	d["winupdatepolicy"] = []any{}
	d["applied_policies"] = map[string]any{}
	d["custom_fields"] = []any{}
	d["effective_patch_policy"] = patch
	return d
}

var (
	approvePolicy = map[string]any{"critical": "approve", "important": "approve", "moderate": "manual", "low": "manual", "other": "ignore",
		"run_time_frequency": "daily", "run_time_days": []int{1, 2, 3}, "reboot_after_install": "inherit"}
	manualPolicy = map[string]any{"critical": "manual", "important": "manual", "moderate": "manual", "low": "manual", "other": "manual",
		"run_time_frequency": "daily"}
)

const (
	win11   = "Microsoft Windows 11 Pro, 64 bit v23H2 (build 22631.4602)"
	win2019 = "Microsoft Windows Server 2019 Standard, 64 bit v1809 (build 17763.6532)"
	win7    = "Microsoft Windows 7 Professional, 64 bit (build 7601)"
	win10x  = "Microsoft Windows 10 Pro, 32 bit v22H2 (build 19045.5247)"
	ubuntu  = "Ubuntu 24.04 LTS, 64 bit (kernel 6.8.0-50-generic)"
	macos   = "Darwin 14.5 arm64"
)

// contoso sets the fake up with client Contoso (1): Main Office (11) and
// Warehouse (12); and client Fabrikam (2): Head Office (21).
func (f *fakeTRMM) contoso() {
	f.mu.Lock()
	defer f.mu.Unlock()
	site := func(id int64, name string, client int64, clientName string, n int) map[string]any {
		return map[string]any{"id": id, "name": name, "client": client, "client_name": clientName, "custom_fields": []any{},
			"agent_count": n, "maintenance_mode": false, "failing_checks": map[string]any{"error": false, "warning": false}}
	}
	main := site(11, "Main Office", 1, "Contoso", 6)
	ware := site(12, "Warehouse", 1, "Contoso", 2)
	head := site(21, "Head Office", 2, "Fabrikam", 1)
	f.clients = []map[string]any{
		{"id": 1, "name": "Contoso", "sites": []any{main, ware}, "custom_fields": []any{}, "agent_count": 8, "maintenance_mode": false,
			"failing_checks": map[string]any{"error": false, "warning": false}, "block_policy_inheritance": false},
		{"id": 2, "name": "Fabrikam", "sites": []any{head}, "custom_fields": []any{}, "agent_count": 1},
	}
	f.sites = []map[string]any{main, ware, head}
	f.agents[11] = []map[string]any{
		listAgent(1, "WS-01", "Main Office", "Contoso", "windows", "amd64", win11, "online", "SN-WS-0001", "workstation"),
		listAgent(2, "SRV-01", "Main Office", "Contoso", "windows", "amd64", win2019, "online", "SN-SRV-0002", "server"),
		listAgent(3, "OLD-01", "Main Office", "Contoso", "windows", "amd64", win7, "online", "SN-OLD-0003", "workstation"),
		listAgent(4, "MAC-01", "Main Office", "Contoso", "darwin", "arm64", macos, "online", "C02XYZ0004", "workstation"),
		listAgent(5, "LNX-01", "Main Office", "Contoso", "linux", "amd64", ubuntu, "online", "SN-LNX-0005", "server"),
		listAgent(6, "WS-06", "Main Office", "Contoso", "windows", "amd64", win11, "offline", "SN-WS-0006", "workstation"),
	}
	f.agents[12] = []map[string]any{
		listAgent(7, "WS-07", "Warehouse", "Contoso", "windows", "386", win10x, "online", "SN-WS-0007", "workstation"),
		listAgent(8, "WS-08", "Warehouse", "Contoso", "windows", "amd64", win11, "overdue", "To be filled by O.E.M.", "workstation"),
	}
	f.agents[21] = []map[string]any{
		listAgent(9, "WS-09", "Head Office", "Fabrikam", "windows", "arm64", "Microsoft Windows 11 Pro, v23H2 (build 22631.4602)", "online", "SN-WS-0009", "workstation"),
	}
	for site, list := range f.agents {
		for i, a := range list {
			tz := "Europe/London"
			if site == 12 && i == 0 {
				tz = "America/New_York"
			}
			patch := manualPolicy
			if i%2 == 1 {
				patch = approvePolicy
			}
			f.details[a["agent_id"].(string)] = detailOf(a, site, tz, patch)
		}
	}
}

// setDetail changes a computer's detail.
func (f *fakeTRMM) setDetail(n int, key string, v any) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.details[agentID(n)][key] = v
}
