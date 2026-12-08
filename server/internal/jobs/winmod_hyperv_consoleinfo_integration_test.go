//go:build integration

package jobs

import (
	"encoding/json"
	"net/netip"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/relay"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// consoleInfoOut is what the host's console_info script printed in the rc.33 proof (HV1, VM hv-win-a), as the agent reports it.
const consoleInfoOut = winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"listening":true,"allowRule":true,"allowScopeAny":true,"enhancedMode":true,` +
	`"addresses":["172.16.0.85","2602:f7e3:0:3:ba78:8463:a82d:b2e","10.77.0.1"],"prefixes":[24,64,24],` +
	`"addressNames":["Ethernet","Ethernet","vEthernet (internal)"],"addressKinds":["lan","lan","internal"],"defaultAddresses":["172.16.0.85"],` +
	`"stateOk":true,"guestAddresses":["10.77.0.11"],"guestSuggested":["10.77.0.11"],"tempAccountOk":true},"error":null}` + "\n"

// The rc.33 proof found that the server's refusal of the host's own address never fired: console_info had no Freshness, so no
// snapshot was stored and the check had no facts. This runs the real action through the real run path (start and result), reads the
// row the same way the relay's open does, and checks the three answers: the host's own addresses are refused, the VM's is not, and
// without a run (or after the facts expire) the open is refused with console_info_needed.
func TestConsoleInfoIsStoredAndDecidesAGuestAddress(t *testing.T) {
	f := lifecycleFixture(t)
	admin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	check := func(addr string) error {
		return relay.CheckGuestTarget(f.ctx, f.db, time.Now, dev, lcVM, netip.MustParseAddr(addr))
	}
	code := func(err error) string {
		if e, ok := apperr.As(err); ok {
			return e.Code
		}
		if err != nil {
			return err.Error()
		}
		return ""
	}

	if got := code(check("10.77.0.11")); got != "console_info_needed" {
		t.Fatalf("with no console_info stored: %q", got)
	}
	r, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: "hyperv.console_info", Params: json.RawMessage(`{"vmId":"` + lcVM + `"}`)})
	if err != nil {
		t.Fatal(err)
	}
	if st, err := f.svc.Start(f.ctx, dev, r.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	if err := f.svc.Result(f.ctx, dev, r.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: consoleInfoOut}); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.console_info'`, dev); n != 1 {
		t.Fatalf("the console_info result was not stored (%d rows): the server has no facts to check an address against", n)
	}
	for _, a := range []string{"172.16.0.85", "10.77.0.1", "2602:f7e3:0:3:ba78:8463:a82d:b2e"} {
		if got := code(check(a)); got != "target_not_vm_address" {
			t.Errorf("%s: %q", a, got)
		}
	}
	if got := code(check("10.77.0.99")); got != "target_not_vm_address" {
		t.Errorf("an address the host did not find for the VM: %q", got)
	}
	if got := code(check("10.77.0.11")); got != "" {
		t.Errorf("the VM's own address: %q", got)
	}
	f.exec(`UPDATE windows_module_snapshots SET taken_at = now() - interval '11 minutes' WHERE device_id = $1 AND action = 'hyperv.console_info'`, dev)
	if got := code(check("10.77.0.11")); got != "console_info_needed" {
		t.Errorf("old facts: %q", got)
	}
}
