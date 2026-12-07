package relay

import (
	"bytes"
	"encoding/json"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/access"
)

// What the relay sends the host is what the action's real schema accepts and what the agent's real parser takes. Both
// sides are tied to the golden files of internal/hvaccess/testdata (the agent's half is agent/hvrelay/contract_test.go).
// No stub sits between the builder and the validation: rc.30 sent a relative stream path the schema refused.
func TestRelayParamsMatchSchemaAndGolden(t *testing.T) {
	cat, err := winmod.NewCatalog(access.Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	id := uuid.MustParse("11111111-2222-4333-8444-555555555555")
	const vm = "0a1b2c3d-1111-4222-8333-444455556666"
	const token = "golden-test-token-not-secret"
	golden := func(name string) []byte {
		b, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "internal", "hvaccess", "testdata", name))
		if err != nil {
			t.Fatal(err)
		}
		return bytes.TrimSpace(b)
	}
	for _, c := range []struct {
		name, action string
		params       json.RawMessage
	}{
		{"relay_open_console.json", hvaccess.ActionRelayOpen, relayOpenParams(id, hvaccess.KindConsole, vm, netip.Addr{}, 0, token, false, 0)},
		{"relay_open_console_temp.json", hvaccess.ActionRelayOpen, relayOpenParams(id, hvaccess.KindConsole, vm, netip.Addr{}, 0, token, true, 28800)},
		{"relay_open_guest_rdp.json", hvaccess.ActionRelayOpen, relayOpenParams(id, hvaccess.KindGuestRDP, vm, netip.MustParseAddr("10.77.0.11"), 3389, token, false, 0)},
		{"relay_close.json", hvaccess.ActionRelayClose, relayCloseParams(id)},
	} {
		if !bytes.Equal(c.params, golden(c.name)) {
			t.Errorf("%s: the server builds %s", c.name, c.params)
		}
		a, ok := cat.Lookup("hyperv." + c.action)
		if !ok {
			t.Fatalf("no action %s", c.action)
		}
		if _, err := a.Validate(c.params); err != nil {
			t.Errorf("%s: the action's schema refuses what the server sends: %v", c.name, err)
		}
	}
}

// A relay job changes no VM, so it must not drop the host's inventory: a Changes action with no Invalidates drops every snapshot of
// its module, and the next open then found no VM (404).
func TestRelayActionsKeepTheInventory(t *testing.T) {
	for _, a := range access.Actions() {
		if !a.Changes {
			continue
		}
		if len(a.Invalidates) == 0 {
			t.Errorf("%s drops every snapshot of the module", a.Name)
		}
		for _, n := range a.Invalidates {
			if n == "hyperv.inventory" {
				t.Errorf("%s drops the inventory", a.Name)
			}
		}
	}
}

// A VM the last inventory lists as Off is refused with a sentence that says the state is from the last read and offers a refresh.
func TestNotRunningRefusalSaysHowOldTheStateIs(t *testing.T) {
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	for _, c := range []struct {
		taken time.Time
		want  string
	}{
		{now.Add(-20 * time.Second), "less than a minute ago"},
		{now.Add(-7 * time.Minute), "7 minutes ago"},
		{now.Add(-3 * time.Hour), "3 hours ago"},
		{time.Time{}, "at the last refresh"},
	} {
		err := notRunningRefusal(&vm{state: "off", taken: c.taken}, now)
		ae, ok := apperr.As(err)
		if !ok || ae.Code != "vm_not_running" || !strings.Contains(ae.Message, c.want) || !strings.Contains(ae.Message, "refresh the list") {
			t.Errorf("%v: %v", c.want, err)
		}
	}
}
