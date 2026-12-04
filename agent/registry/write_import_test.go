package registry

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// What an import needs of the agent (ADR-0067, Import): keys made only when
// missing, deletes that are fine when there is nothing to delete, and a stop
// at the first item that is not made.

func TestEnsuredItemsAreSuccessesThatChangeNothing(t *testing.T) {
	f := newWritable()
	vendor := []string{"SOFTWARE", "Vendor"}
	name := "gone"
	res := change(t, f, false,
		agentproto.RegItem{Action: agentproto.ActCreateKey, Path: vendor, Ensure: true},
		agentproto.RegItem{Action: agentproto.ActCreateKey, Path: append(append([]string{}, vendor...), "New"), Ensure: true},
		agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: vendor, Name: &name, Ensure: true},
		agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: append(append([]string{}, vendor...), "Nothing"), Ensure: true},
		agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: []string{"SOFTWARE", "NoParent", "Nothing"}, Ensure: true},
		agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: []string{"SOFTWARE", "NoParent"}, Name: &name, Ensure: true},
	)
	want := []string{agentproto.OutUnchanged, agentproto.OutChanged, agentproto.OutUnchanged, agentproto.OutUnchanged, agentproto.OutUnchanged, agentproto.OutUnchanged}
	for i, o := range res.Outcomes {
		if !o.OK || o.Code != want[i] {
			t.Errorf("item %d: %+v", i, o)
		}
	}
	// Only the key that was made has a backup; an ensured item that found nothing to do has none.
	if len(res.Backups) != 1 || res.Backups[0].I != 1 {
		t.Errorf("backups %+v", res.Backups)
	}
	// Without ensure the same deletes are not found.
	res = change(t, f, false, agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: vendor, Name: &name},
		agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: append(append([]string{}, vendor...), "Nothing")})
	if res.Outcomes[0].Code != agentproto.OutNotFound || res.Outcomes[1].Code != agentproto.OutNotFound {
		t.Errorf("%+v", res.Outcomes)
	}
}

func TestAChangeThatStopsOnErrorSkipsTheRest(t *testing.T) {
	f := newWritable()
	app := []string{"SOFTWARE", "Vendor", "App"}
	f.add(registryrules.HKLM, app...).denyWrite = true
	items := []agentproto.RegItem{setItem([]string{"SOFTWARE", "Vendor"}, "ok", 1), setItem(app, "denied", 2), setItem([]string{"SOFTWARE", "Vendor"}, "never", 3)}
	in := agentproto.RegistryInput{Op: "change", Items: items, StopOnError: true}
	res, _ := run(t, f, in, Options{})
	got := []string{res.Outcomes[0].Code, res.Outcomes[1].Code, res.Outcomes[2].Code}
	if got[0] != agentproto.OutChanged || got[1] != agentproto.OutDenied || got[2] != agentproto.OutSkipped {
		t.Fatalf("%v", got)
	}
	if _, ok := f.add(registryrules.HKLM, "SOFTWARE", "Vendor").vals["never"]; ok {
		t.Error("an item after the failure was made")
	}
	// Without the flag the later items are still made.
	in.StopOnError = false
	res, _ = run(t, f, in, Options{})
	if res.Outcomes[2].Code != agentproto.OutChanged {
		t.Errorf("%+v", res.Outcomes[2])
	}
}
