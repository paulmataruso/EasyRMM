package access

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// The three actions as data: the plan's section 10.1 row for each (permission, timeout, wait), the native ones quick.
func TestCatalogue(t *testing.T) {
	c := catalog(t)
	type row struct {
		perm    rbac.Permission
		timeout int
		wait    time.Duration
		native  bool
	}
	want := map[string]row{
		"console_info": {rbac.PermHyperVView, 20, 15 * time.Second, false},
		"relay_open":   {rbac.PermHyperVConsole, 25, 15 * time.Second, true},
		"relay_close":  {rbac.PermHyperVConsole, 10, 15 * time.Second, true},
	}
	if len(c.Actions()) != len(want) {
		t.Fatalf("%d actions", len(c.Actions()))
	}
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Fatalf("no %s", name)
		}
		if a.Permission != w.perm || a.Timeout != w.timeout || a.Wait != w.wait || a.IsNative() != w.native || a.Quick != w.native {
			t.Errorf("%s: %+v", name, a)
		}
		if a.Sensitive || a.Destructive {
			t.Errorf("%s: sensitive or destructive", name)
		}
	}
	// The names are the contract's, and the native ones are the contract's native list.
	for _, n := range hvaccess.NativeActions {
		// The SSH install's natives are the install package's own (install/linux.go).
		if n != hvaccess.ActionRelayOpen && n != hvaccess.ActionRelayClose {
			continue
		}
		if a, ok := c.Lookup("hyperv." + n); !ok || !a.IsNative() {
			t.Errorf("%s is not a native action here", n)
		}
	}
	if NativeRelayOpen != "hyperv."+hvaccess.ActionRelayOpen || NativeRelayClose != "hyperv."+hvaccess.ActionRelayClose {
		t.Error("the native names differ from the contract")
	}
}

func TestPinsMatchScripts(t *testing.T) {
	entries, err := scriptFS.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 || len(pins) != 1 {
		t.Fatalf("%d scripts, %d pins", len(entries), len(pins))
	}
	a, _ := catalog(t).Lookup("hyperv.console_info")
	if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
		t.Fatal("run gen.sh and review pins.go")
	}
	// The body (the shared library has its own checks) reads; it changes nothing and reaches nothing else.
	body, err := os.ReadFile("src/console_info.body")
	if err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"Set-", "New-", "Remove-", "Start-", "Stop-Service", "Restart-", "Enable-", "Disable-", "Invoke-", "-ComputerName", "-CimSession", "$env:", "Get-VMKvp", "GuestNetworkAdapterConfiguration"} {
		if strings.Contains(string(body), bad) {
			t.Errorf("console_info contains %s", bad)
		}
	}
}

// relay_open's parameters: the stream address must be the relay path on a wss URL, the token is a sealed secret, and a console or
// guest kind is all it takes.
func TestRelayOpenParameters(t *testing.T) {
	a, _ := catalog(t).Lookup("hyperv.relay_open")
	const session = "11111111-2222-4333-8444-555555555555"
	good := map[string]any{"sessionId": session, "kind": "console", "vmId": session, "streamUrl": "wss://rmm.example.com:8443/api/agent/v1/hyperv/relay/" + session, "token": strings.Repeat("a", 43)}
	raw := func(m map[string]any) json.RawMessage { b, _ := json.Marshal(m); return b }
	if _, err := a.Validate(raw(good)); err != nil {
		t.Fatalf("good: %v", err)
	}
	bad := map[string]func(m map[string]any){
		"kind":       func(m map[string]any) { m["kind"] = "tcp" },
		"url scheme": func(m map[string]any) { m["streamUrl"] = "https://x/api/agent/v1/hyperv/relay/" + session },
		"url path":   func(m map[string]any) { m["streamUrl"] = "wss://x/other" },
		"url query":  func(m map[string]any) { m["streamUrl"] = "wss://x/api/agent/v1/hyperv/relay/" + session + "?token=a" },
		"short":      func(m map[string]any) { m["token"] = "abc" },
		"port":       func(m map[string]any) { m["port"] = 70000 },
		"extra":      func(m map[string]any) { m["extra"] = "x" },
		"vm":         func(m map[string]any) { m["vmId"] = "name" },
	}
	for name, f := range bad {
		m := map[string]any{}
		for k, v := range good {
			m[k] = v
		}
		f(m)
		if _, err := a.Validate(raw(m)); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	// The token never appears in the audit form of the parameters.
	chk, err := a.Validate(raw(good))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(chk.Params), strings.Repeat("a", 43)) || strings.Contains(fmt.Sprint(chk.Audit), strings.Repeat("a", 43)) {
		t.Fatal("the token is in the job's kept parameters or the audit")
	}
	if len(chk.Secrets) != 1 {
		t.Fatalf("%d secrets", len(chk.Secrets))
	}
}

// What console_info prints is read as the contract's type; a field it does not know is refused.
func TestConsoleInfoDecode(t *testing.T) {
	a, _ := catalog(t).Lookup("hyperv.console_info")
	ok := `{"listening":true,"allowRule":true,"allowScopeAny":true,"enhancedMode":false,"addresses":["172.16.0.85"],"prefixes":[24],"stateOk":true,"stateCode":""}`
	if _, err := a.Decode(json.RawMessage(ok)); err != nil {
		t.Fatal(err)
	}
	if _, err := a.Decode(json.RawMessage(`{"listening":true,"extra":1}`)); err == nil {
		t.Fatal("an unknown field was accepted")
	}
}
