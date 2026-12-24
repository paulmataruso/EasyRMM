package trmmimport

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func code(err error) string {
	if ae, ok := apperr.As(err); ok {
		return ae.Code
	}
	return ""
}

// noKey fails the test when an error, its fields or its message hold a key.
func noKey(t *testing.T, err error, keys ...string) {
	t.Helper()
	if err == nil {
		return
	}
	texts := []string{err.Error()}
	if ae, ok := apperr.As(err); ok {
		texts = append(texts, ae.Message)
		for k, v := range ae.Fields {
			texts = append(texts, k, v)
		}
	}
	for _, s := range texts {
		for _, k := range keys {
			if strings.Contains(s, k) {
				t.Errorf("the error holds the key: %q", s)
			}
		}
	}
}

func TestParseAddress(t *testing.T) {
	for in, want := range map[string]string{
		"https://API.Example.com":      "https://api.example.com",
		" https://api.example.com/ ":   "https://api.example.com",
		"https://api.example.com:443":  "https://api.example.com",
		"https://api.example.com:8443": "https://api.example.com:8443",
		"https://10.1.2.3":             "https://10.1.2.3",
		"https://[fd00::5]:8443":       "https://[fd00::5]:8443",
		"HTTPS://api.example.com.":     "https://api.example.com",
	} {
		got, err := ParseAddress(in)
		if err != nil || got != want {
			t.Errorf("ParseAddress(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, in := range []string{"", "http://api.example.com", "api.example.com", "ftp://api.example.com", "https://user:pw@api.example.com",
		"https://api.example.com/api", "https://api.example.com/?x=1", "https://api.example.com/#x", "https://", "https://" + strings.Repeat("a", 300)} {
		if _, err := ParseAddress(in); err == nil {
			t.Errorf("ParseAddress(%q) accepted it", in)
		} else if ae, ok := apperr.As(err); !ok || ae.Kind != apperr.KindInvalid {
			t.Errorf("ParseAddress(%q): %v", in, err)
		}
	}
}

func TestCheckKeyNeverEchoesIt(t *testing.T) {
	if err := CheckKey(fakeKey); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"", "has space in it", "tab\there", strings.Repeat("K", 201), "ünïcode-key-value"} {
		err := CheckKey(k)
		if err == nil {
			t.Errorf("CheckKey(%q) accepted it", k)
		}
		if k != "" {
			noKey(t, err, k)
		}
	}
}

func TestFingerprints(t *testing.T) {
	hex := strings.Repeat("ab", 32)
	for _, in := range []string{hex, strings.ToUpper(hex), strings.TrimSuffix(strings.Repeat("AB:", 32), ":"), " " + hex + " "} {
		got, err := ParseFingerprint(in)
		if err != nil || got != hex {
			t.Errorf("ParseFingerprint(%q) = %q, %v", in, got, err)
		}
	}
	if got, err := ParseFingerprint(""); err != nil || got != "" {
		t.Errorf("empty: %q, %v", got, err)
	}
	for _, in := range []string{"abc", strings.Repeat("zz", 32), strings.Repeat("ab", 31)} {
		if _, err := ParseFingerprint(in); err == nil {
			t.Errorf("ParseFingerprint(%q) accepted it", in)
		}
	}
	if got := formatFingerprint("0a1b"); got != "0A:1B" {
		t.Errorf("formatFingerprint = %q", got)
	}
}

func TestReadsWithTheKeyInItsHeader(t *testing.T) {
	f := newFakeTRMM(t)
	f.contoso()
	cl := f.client(t, fakeKey)
	ctx := context.Background()
	di, err := cl.DashInfo(ctx)
	if err != nil || di.Version != "1.6.1" {
		t.Fatalf("DashInfo = %+v, %v", di, err)
	}
	clients, err := cl.Clients(ctx)
	if err != nil || len(clients) != 2 || len(clients[0].Sites) != 2 || clients[0].Sites[1].Name != "Warehouse" {
		t.Fatalf("Clients = %+v, %v", clients, err)
	}
	sites, err := cl.Sites(ctx)
	if err != nil || len(sites) != 3 || sites[2].ClientName != "Fabrikam" || sites[0].AgentCount != 6 {
		t.Fatalf("Sites = %+v, %v", sites, err)
	}
	list, err := cl.SiteAgents(ctx, 11)
	if err != nil || len(list) != 6 || list[1].Hostname != "SRV-01" || list[1].MonitoringType != "server" {
		t.Fatalf("SiteAgents = %+v, %v", list, err)
	}
	d, err := cl.Agent(ctx, agentID(2))
	if err != nil || d.SiteID != 11 || d.Timezone != "Europe/London" || d.PatchPolicy == nil || !d.PatchPolicy.Approves() {
		t.Fatalf("Agent = %+v, %v", d, err)
	}
	want := []string{"GET /core/dashinfo/", "GET /clients/", "GET /clients/sites/", "GET /agents/?site=11&detail=true", "GET /agents/" + agentID(2) + "/"}
	got := f.callList()
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Errorf("calls %q", got)
	}
	for _, k := range f.keys {
		if k != fakeKey {
			t.Errorf("header %s was %q", HeaderAPIKey, k)
		}
	}
}

func TestRunScriptSendsTheFixedBody(t *testing.T) {
	f := newFakeTRMM(t)
	f.contoso()
	cl := f.client(t, fakeKey)
	ans, err := cl.RunScript(context.Background(), agentID(1), "powershell", "Write-Output 'hello'")
	if err != nil || !ans.HasCode || ans.Retcode != 0 || !strings.Contains(ans.Stdout, "installed") {
		t.Fatalf("RunScript = %+v, %v", ans, err)
	}
	s := f.scriptCalls()
	if len(s) != 1 || s[0].AgentID != agentID(1) {
		t.Fatalf("scripts %+v", s)
	}
	b := s[0].Body
	if b.Shell != "powershell" || b.Code != "Write-Output 'hello'" || b.Timeout != ScriptTimeout || b.RunAsUser || len(b.Args) != 0 || len(b.EnvVars) != 0 {
		t.Errorf("body %+v", b)
	}
	for _, field := range []string{`"code"`, `"shell"`, `"args":[]`, `"env_vars":[]`, `"timeout":600`, `"run_as_user":false`} {
		if !strings.Contains(s[0].Raw, field) {
			t.Errorf("body %s lacks %s", s[0].Raw, field)
		}
	}
	if _, err := cl.RunScript(context.Background(), "bulkrecovery", "shell", "x"); !errors.Is(err, errBadCall) {
		t.Errorf("RunScript on a path: %v", err)
	}
}

func TestRedirectsAreRefused(t *testing.T) {
	f := newFakeTRMM(t)
	f.contoso()
	for _, s := range []int{http.StatusMovedPermanently, http.StatusFound, http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
		f.mu.Lock()
		f.status["/core/dashinfo/"] = s
		f.mu.Unlock()
		_, err := f.client(t, fakeKey).DashInfo(context.Background())
		if code(err) != CodeRedirect {
			t.Errorf("HTTP %d: %v", s, err)
		}
		noKey(t, err, fakeKey)
	}
	for _, c := range f.callList() {
		if c != "GET /core/dashinfo/" {
			t.Errorf("the redirect was followed: %s", c)
		}
	}
}

func TestErrorsNeverHoldTheKey(t *testing.T) {
	f := newFakeTRMM(t)
	f.contoso()
	ctx := context.Background()
	// A key TRMM refuses: the field names the permission, never the key.
	wrong := "WRONGKEY0123456789ABCDEFGHIJKLMN"
	_, err := f.client(t, wrong).Clients(ctx)
	if code(err) != CodeKeyRefused {
		t.Fatalf("wrong key: %v", err)
	}
	if ae, _ := apperr.As(err); !strings.Contains(ae.Fields["key"], "List Clients") {
		t.Errorf("fields %v", ae.Fields)
	}
	noKey(t, err, wrong, fakeKey)
	for target, status := range map[string]int{"/clients/sites/": 403, "/core/dashinfo/": 500, "/agents/?site=11&detail=true": 404} {
		f.mu.Lock()
		f.status = map[string]int{target: status}
		f.mu.Unlock()
		cl := f.client(t, fakeKey)
		var err error
		switch target {
		case "/clients/sites/":
			_, err = cl.Sites(ctx)
		case "/core/dashinfo/":
			_, err = cl.DashInfo(ctx)
		default:
			_, err = cl.SiteAgents(ctx, 11)
		}
		if err == nil {
			t.Errorf("%s answered %d without an error", target, status)
		}
		noKey(t, err, fakeKey)
	}
	// An answer that is not JSON, and one too large.
	bad := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/clients/" {
			_, _ = w.Write([]byte(`{"not": "a list"` + fakeKey))
			return
		}
		_, _ = w.Write([]byte(strings.Repeat("x", maxSmall+10)))
	}))
	defer bad.Close()
	cfg := clientConfig{address: fakeAddress, key: fakeKey, dial: (&fakeTRMM{srv: bad}).dial, roots: (&fakeTRMM{srv: bad}).roots()}
	cl, err := newClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	_, err = cl.Clients(ctx)
	if code(err) != CodeBadAnswer {
		t.Errorf("not JSON: %v", err)
	}
	noKey(t, err, fakeKey)
	_, err = cl.DashInfo(ctx)
	if code(err) != CodeAnswerTooBig {
		t.Errorf("too large: %v", err)
	}
	// Nothing answers.
	f.srv.Close()
	_, err = f.client(t, fakeKey).DashInfo(ctx)
	if code(err) != CodeUnreachable {
		t.Errorf("closed: %v", err)
	}
	noKey(t, err, fakeKey)
}

func TestTimeoutIsUnreachable(t *testing.T) {
	// The stand-in answers only once the test is over: a handler that returned
	// when its request's context ended could send an empty 200 first on a busy
	// machine, which the client rightly calls a bad answer.
	release := make(chan struct{})
	slow := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-time.After(30 * time.Second):
		}
	}))
	defer slow.Close()
	defer close(release)
	stand := &fakeTRMM{srv: slow}
	cl, err := newClient(clientConfig{address: fakeAddress, key: fakeKey, dial: stand.dial, roots: stand.roots()})
	if err != nil {
		t.Fatal(err)
	}
	var out DashInfo
	err = cl.do(context.Background(), callDashInfo(), nil, &out, maxSmall, 100*time.Millisecond)
	if code(err) != CodeUnreachable || !strings.Contains(err.Error(), "did not answer in time") {
		t.Errorf("timeout: %v", err)
	}
	noKey(t, err, fakeKey)
}

func TestCertificateNotTrustedThenPinned(t *testing.T) {
	f := newFakeTRMM(t)
	ctx := context.Background()
	// The system's trust does not know the stand-in's certificate.
	cl, err := newClient(clientConfig{address: fakeAddress, key: fakeKey, dial: f.dial})
	if err != nil {
		t.Fatal(err)
	}
	_, err = cl.DashInfo(ctx)
	ae, ok := apperr.As(err)
	want := Fingerprint(f.srv.Certificate().Raw)
	if !ok || ae.Code != CodeCertificate || ae.Fields["certificateSha256"] != want {
		t.Fatalf("untrusted: %v %+v", err, ae)
	}
	noKey(t, err, fakeKey)
	if len(f.callList()) != 0 {
		t.Fatal("a request reached a server whose certificate was not trusted")
	}
	pin, err := ParseFingerprint(want)
	if err != nil {
		t.Fatal(err)
	}
	cl, err = newClient(clientConfig{address: fakeAddress, key: fakeKey, pin: pin, dial: f.dial})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := cl.DashInfo(ctx); err != nil {
		t.Fatalf("pinned: %v", err)
	}
	// Another pin is refused, naming the certificate's fingerprint.
	cl, err = newClient(clientConfig{address: fakeAddress, key: fakeKey, pin: strings.Repeat("00", 32), dial: f.dial})
	if err != nil {
		t.Fatal(err)
	}
	_, err = cl.DashInfo(ctx)
	if ae, ok := apperr.As(err); !ok || ae.Code != CodeCertificate || ae.Fields["certificateSha256"] != want {
		t.Errorf("wrong pin: %v", err)
	}
	if len(f.callList()) != 1 {
		t.Errorf("calls %q", f.callList())
	}
}

// TestAddressPolicy: the client dials through the address policy, which
// refuses loopback, link-local, cloud metadata and the server's own
// addresses before connecting; only IP literals are used, so no name is
// looked up.
func TestAddressPolicy(t *testing.T) {
	ctx := context.Background()
	own := addrpolicy.Env{}
	for _, addr := range []string{"https://127.0.0.1:9", "https://169.254.169.254", "https://[::1]:9", "https://[fe80::1]:9", "https://0.0.0.0:9"} {
		cl, err := newClient(clientConfig{address: addr, key: fakeKey, env: own})
		if err != nil {
			t.Fatal(err)
		}
		_, err = cl.DashInfo(ctx)
		if ae, ok := apperr.As(err); !ok || ae.Kind != apperr.KindInvalid || ae.Fields["address"] == "" {
			t.Errorf("%s: %v", addr, err)
		}
		noKey(t, err, fakeKey)
	}
	// A private address is allowed by the policy (refused here only by the
	// fake's dial hook, which this case does not use): the check passes.
	for _, a := range []string{"10.1.2.3", "172.16.5.4", "192.168.1.10", "fd00::5"} {
		if why := addrpolicy.Refuse(&own, addrpolicy.Organization, mustAddr(t, a), privateNets); why != "" {
			t.Errorf("%s is refused: %s", a, why)
		}
	}
	if _, err := newClient(clientConfig{address: "http://10.1.2.3", key: fakeKey}); err == nil {
		t.Error("an http address was accepted")
	}
}

func TestCheckVersion(t *testing.T) {
	for _, v := range []string{"1.6.1", "v1.0.0", "1.0", "2.0.0", "10.1"} {
		if err := CheckVersion(v); err != nil {
			t.Errorf("%s: %v", v, err)
		}
	}
	for _, v := range []string{"0.20.1", "0.9", "", "abc", "v0.1"} {
		err := CheckVersion(v)
		if code(err) != CodeVersion {
			t.Errorf("%q: %v", v, err)
		}
		if v != "" && !strings.Contains(err.Error(), v) {
			t.Errorf("%q: the error does not name the version: %v", v, err)
		}
	}
}

func TestPermissionNames(t *testing.T) {
	c, _ := callAgent(agentID(1))
	s, _ := callSiteAgents(1)
	r, _ := callRunScript(agentID(1))
	for cl, want := range map[call]string{callDashInfo(): "any key", callClients(): "List Clients", callSites(): "List Sites", c: "List Agents", s: "List Agents", r: "Run Script"} {
		if got := permissionFor(cl); got != want {
			t.Errorf("%s: %s", cl.name, got)
		}
	}
}
