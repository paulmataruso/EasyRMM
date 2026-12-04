package defender

import (
	"encoding/json"
	"errors"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func lookingAt(snaps map[string]string) winmod.SnapshotLookup {
	return func(action string, _ time.Duration) (json.RawMessage, bool) {
		s, ok := snaps[action]
		return json.RawMessage(s), ok
	}
}

func isManaged(err error) bool {
	var e *apperr.Error
	return errors.As(err, &e) && e.Kind == apperr.KindConflict && e.Code == "managed_by_policy"
}

func TestGuardsRefuseWhatTheLastReadSaysIsOwned(t *testing.T) {
	look := lookingAt(map[string]string{
		"defender.preferences_read": `{"tamperProtected":true,"fields":[
			{"name":"MAPSReporting","managedBy":"group_policy"},
			{"name":"ScanScheduleDay","managedBy":null},
			{"name":"PUAProtection","managedBy":"unknown_owner"}]}`,
		"defender.asr_read": `{"supported":true,"rules":[{"id":"be9ba2d9-53ea-4cdc-84e5-9b1eeee46550","mode":"Enabled","managedBy":"mdm"}]}`,
	})
	cases := []struct {
		name string
		g    func(winmod.SnapshotLookup, map[string]any) error
		p    map[string]any
		want bool
	}{
		{"owned field", guardPreference, map[string]any{"field": "MAPSReporting"}, true},
		{"free field", guardPreference, map[string]any{"field": "ScanScheduleDay"}, false},
		{"unknown owner stays writable", guardPreference, map[string]any{"field": "PUAProtection"}, false},
		{"unlisted field", guardPreference, map[string]any{"field": "Nope"}, false},
		{"owned rule", guardASR, map[string]any{"id": "be9ba2d9-53ea-4cdc-84e5-9b1eeee46550"}, true},
		{"free rule", guardASR, map[string]any{"id": "d4f940ab-401b-4efc-aadc-ad5f3c50688a"}, false},
		{"tamper locks exclusions", guardTamper, nil, true},
	}
	for _, c := range cases {
		if got := isManaged(c.g(look, c.p)); got != c.want {
			t.Errorf("%s: refused = %v, want %v", c.name, got, c.want)
		}
	}
}

func TestGuardsAllowWithoutARead(t *testing.T) {
	none := lookingAt(nil)
	for _, g := range []func(winmod.SnapshotLookup, map[string]any) error{guardPreference, guardASR, guardTamper} {
		if err := g(none, map[string]any{"field": "MAPSReporting", "id": "x"}); err != nil {
			t.Errorf("no snapshot must not refuse: %v", err)
		}
	}
	off := lookingAt(map[string]string{"defender.preferences_read": `{"tamperProtected":false,"fields":[]}`})
	if err := guardTamper(off, nil); err != nil {
		t.Errorf("tamper off must not refuse: %v", err)
	}
}

func TestChangesAreGuardedAndScansShareOneSlot(t *testing.T) {
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	for _, n := range []string{"preferences_set", "preferences_weaken", "asr_set", "asr_weaken", "exclusion_add", "exclusion_remove"} {
		if a, _ := c.Lookup("defender." + n); a.Guard == nil {
			t.Errorf("%s has no managed-by-policy guard", n)
		}
	}
	for _, n := range []string{"scan_quick", "scan_full", "scan_custom"} {
		a, _ := c.Lookup("defender." + n)
		if a.OneAtATime != "scan" || a.BusyCode != "scan_running" {
			t.Errorf("%s is not in the scan group", n)
		}
	}
	if a, _ := c.Lookup("defender.scan_cancel"); a.OneAtATime != "" {
		t.Error("cancelling must be allowed while a scan runs")
	}
}
