package registry

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// What goes wrong in a write, and what the result says: nothing is forced,
// and nothing is reported as made that was not.

func vendorApp(f *fake) (*fnode, []string) {
	p := []string{"SOFTWARE", "Vendor", "App"}
	return f.add(registryrules.HKLM, p...), p
}

func setItem(p []string, name string, n uint32) agentproto.RegItem {
	return agentproto.RegItem{Action: agentproto.ActSetValue, Path: p, Name: &name, Type: registryrules.TypeDWord, Data: b64(dword(n))}
}

func TestWriteFailuresAreReportedNotHidden(t *testing.T) {
	f := newWritable()
	k, p := vendorApp(f)
	k.set("v", 4, dword(1))

	k.setErr = ErrDenied
	res := change(t, f, false, setItem(p, "v", 2))
	if o := res.Outcomes[0]; o.OK || o.Code != agentproto.OutDenied || len(res.Backups) != 1 {
		t.Errorf("denied set: %+v", o)
	}
	k.setErr = errors.New("disk on fire")
	if o := change(t, f, false, setItem(p, "v", 2)).Outcomes[0]; o.OK || o.Code != agentproto.OutFailed || !strings.Contains(o.Message, "disk on fire") {
		t.Errorf("failed set: %+v", o)
	}
	k.setErr = nil

	k.badReadback = true
	if o := change(t, f, false, setItem(p, "v", 2)).Outcomes[0]; o.OK || o.Code != agentproto.OutFailed || !strings.Contains(o.Message, "reading it back") {
		t.Errorf("a write that did not read back: %+v", o)
	}
	k.badReadback = false

	k.delValErr = ErrDenied
	name := "v"
	if o := change(t, f, false, agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: p, Name: &name}).Outcomes[0]; o.OK || o.Code != agentproto.OutDenied {
		t.Errorf("denied delete: %+v", o)
	}
	k.delValErr = nil
	k.ghostValue = true
	if o := change(t, f, false, agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: p, Name: &name}).Outcomes[0]; o.OK || !strings.Contains(o.Message, "still there") {
		t.Errorf("a value that stayed: %+v", o)
	}
	k.ghostValue = false

	// Reopen denied: the key opens for reading and not for writing.
	k.denyWrite = true
	if o := change(t, f, false, agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: p, Name: &name}).Outcomes[0]; o.Code != agentproto.OutDenied {
		t.Errorf("delete on a key that cannot be written: %+v", o)
	}
	k.denyWrite = false

	// A key that is not there, an odd value in the way, an unknown item.
	missing := []string{"SOFTWARE", "Vendor", "Nope"}
	if o := change(t, f, false, setItem(missing, "v", 1)).Outcomes[0]; o.Code != agentproto.OutNotFound {
		t.Errorf("a missing key: %+v", o)
	}
	k.set("odd", registryrules.TypeResourceList, []byte{1})
	if o := change(t, f, false, setItem(p, "odd", 1)).Outcomes[0]; o.Code != agentproto.OutRefused || len(res.Refused) != 0 {
		t.Errorf("a value of a type the editor does not change: %+v", o)
	}
	// An expectation of "absent" against a value that is there.
	it := setItem(p, "v", 9)
	it.Expect = &agentproto.RegExpect{Absent: true}
	if o := change(t, f, false, it).Outcomes[0]; o.Code != agentproto.OutChangedSince {
		t.Errorf("absent expected: %+v", o)
	}
	// An expectation with nothing in it passes.
	it.Expect = &agentproto.RegExpect{}
	if o := change(t, f, false, it).Outcomes[0]; !o.OK {
		t.Errorf("an empty expectation: %+v", o)
	}
}

func TestCreateKeyEdgeCases(t *testing.T) {
	f := newWritable()
	parent := f.add(registryrules.HKLM, "SOFTWARE", "Vendor")
	path := []string{"SOFTWARE", "Vendor", "New"}

	parent.denyWrite = true
	if o := change(t, f, false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: path}).Outcomes[0]; o.Code != agentproto.OutDenied {
		t.Errorf("create without the right: %+v", o)
	}
	parent.denyWrite = false
	parent.createErr = errors.New("quota")
	if o := change(t, f, false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: path}).Outcomes[0]; o.Code != agentproto.OutFailed {
		t.Errorf("create failing: %+v", o)
	}
	parent.createErr = nil
	// A key made on the kernel's name of a refused key is taken back.
	parent.childKernel = `\REGISTRY\MACHINE\SECURITY\Policy`
	res := change(t, f, false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: path})
	if o := res.Outcomes[0]; o.OK || o.Code != agentproto.OutRefused || !strings.Contains(o.Message, "removed again") {
		t.Errorf("create onto a refused key: %+v", o)
	}
	if _, ok := parent.subs["New"]; ok {
		t.Error("the refused key was left in place")
	}
}

func TestDeleteKeyEdgeCases(t *testing.T) {
	f := newWritable()
	base := []string{"SOFTWARE", "Vendor", "K"}
	key := f.add(registryrules.HKLM, base...)
	del := agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: base}

	key.delKeyErr = ErrDenied
	res := change(t, f, true, del)
	if o := res.Outcomes[0]; o.OK || o.Code != agentproto.OutDenied || len(res.Backups) != 1 {
		t.Errorf("denied: %+v", o)
	}
	key.delKeyErr = nil
	f.add(registryrules.HKLM, "SOFTWARE", "Vendor").ghostKey = true
	if o := change(t, f, true, del).Outcomes[0]; o.OK || !strings.Contains(o.Message, "still there") {
		t.Errorf("a key that stayed: %+v", o)
	}
	f.add(registryrules.HKLM, "SOFTWARE", "Vendor").ghostKey = false

	// A subkey that is a link, or lands on a refused key, stops the walk; a subkey that cannot be opened too.
	sub := f.add(registryrules.HKLM, append(append([]string{}, base...), "Sub")...)
	sub.kernel = `\REGISTRY\MACHINE\SECURITY\Policy`
	if o := change(t, f, true, del).Outcomes[0]; o.OK || !strings.Contains(o.Message, "refuses") {
		t.Errorf("a refused subkey: %+v", o)
	}
	sub.kernel = key.kernel + `\Sub`
	sub.denied = true
	if o := change(t, f, true, del).Outcomes[0]; o.OK || !strings.Contains(o.Message, "cannot be opened") {
		t.Errorf("a subkey that cannot be opened: %+v", o)
	}
	sub.denied = false
	key.valuesErr = ErrDenied
	if o := change(t, f, true, del).Outcomes[0]; o.OK || !strings.Contains(o.Message, "values cannot be read") {
		t.Errorf("values that cannot be read: %+v", o)
	}
	key.valuesErr = nil
	key.set("bad\x00name", 1, str("x"))
	if o := change(t, f, true, del).Outcomes[0]; o.OK || !strings.Contains(o.Message, "cannot be kept") {
		t.Errorf("a name that cannot be kept: %+v", o)
	}
	delete(key.vals, "bad\x00name")
	// A masked value in the subtree is marked, and its data goes to the server
	// in the backup, which moves it into the masked store.
	key.set("Password", 1, str("pw"))
	res = change(t, f, true, del)
	if !res.Outcomes[0].OK || !res.Backups[0].Tree[0].Values[0].Masked || res.Backups[0].Tree[0].Values[0].Data != b64(str("pw")) {
		t.Errorf("a masked value in a subtree: %+v", res.Backups)
	}
	// The key is gone: deleting it again is not found.
	if o := change(t, f, true, del).Outcomes[0]; o.Code != agentproto.OutDenied && o.Code != agentproto.OutNotFound {
		t.Errorf("deleting again: %+v", o)
	}
	// Deleting a link key is refused.
	lk := f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "L")
	lk.link = `\REGISTRY\MACHINE\SOFTWARE\Vendor\Real`
	if o := change(t, f, true, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: []string{"SOFTWARE", "Vendor", "L"}}).Outcomes[0]; o.OK {
		t.Errorf("a link was deleted: %+v", o)
	}
}

func TestRestoreKeyEdgeCases(t *testing.T) {
	f := newWritable()
	base := []string{"SOFTWARE", "Vendor", "R"}
	data := b64(dword(4))
	tree := []agentproto.RegTreeKey{
		{Path: []string{"Child", "Deeper"}, Sddl: "D:(A;;GA;;;BA)"},
		{Path: []string{}, Sddl: "D:P(A;;GA;;;SY)", Values: []agentproto.RegTreeValue{{Name: "n", Type: 4, Data: data}, {Name: "Secret", Type: 1, Masked: true}}},
		{Path: []string{"Child"}},
	}
	restore := agentproto.RegItem{Action: agentproto.ActRestoreKey, Path: base, Tree: tree}

	parent := f.add(registryrules.HKLM, "SOFTWARE", "Vendor")
	parent.denyWrite = true
	if o := change(t, f, false, restore).Outcomes[0]; o.Code != agentproto.OutDenied {
		t.Errorf("restore without the right: %+v", o)
	}
	parent.denyWrite = false
	res := change(t, f, false, restore)
	if o := res.Outcomes[0]; !o.OK || o.Code != agentproto.OutRestored {
		t.Fatalf("restore: %+v", o)
	}
	r := f.add(registryrules.HKLM, base...)
	if _, ok := r.vals["Secret"]; ok || len(r.vals) != 1 || r.subs["Child"] == nil || r.subs["Child"].subs["Deeper"].sddl != "D:(A;;GA;;;BA)" {
		t.Errorf("restored %+v", r)
	}
	if o := change(t, f, false, restore).Outcomes[0]; o.Code != agentproto.OutExists {
		t.Errorf("restore over a key: %+v", o)
	}
	// Permissions that cannot be set are said, and the key stays restored.
	delete(parent.subs, "R")
	f.sddlSetErr = errors.New("no")
	if o := change(t, f, false, restore).Outcomes[0]; !o.OK || !strings.Contains(o.Message, "Permissions") {
		t.Errorf("restore with permissions failing: %+v", o)
	}
	f.sddlSetErr = nil
	delete(parent.subs, "R")
	// A value that cannot be set stops the restore with the reason.
	f.setErrAll = ErrDenied
	if o := change(t, f, false, restore).Outcomes[0]; o.OK || o.Code != agentproto.OutDenied {
		t.Errorf("restore with a value failing: %+v", o)
	}
	f.setErrAll = nil
}

func TestTimeRunningOutSkipsTheRest(t *testing.T) {
	f := newWritable()
	f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "A")
	now := time.Date(2026, 12, 3, 9, 0, 0, 0, time.UTC)
	late := false
	f.onSet = func() { late = true }
	o := Options{SearchBudget: time.Second, Now: func() time.Time {
		if late {
			return now.Add(time.Minute)
		}
		return now
	}}
	a := []string{"SOFTWARE", "Vendor", "A"}
	items := []agentproto.RegItem{setItem(a, "a", 1), setItem(a, "b", 2), setItem(a, "c", 3)}
	res, _ := run(t, f, agentproto.RegistryInput{Op: "change", Items: items}, o)
	if len(res.Outcomes) != 3 || !res.Outcomes[0].OK || res.Outcomes[1].Code != agentproto.OutSkipped || res.Outcomes[2].Code != agentproto.OutSkipped || len(res.Backups) != 1 {
		t.Errorf("%+v", res.Outcomes)
	}
}

func TestPrepareOfDeniedAndLargeKeys(t *testing.T) {
	f := newWritable()
	k, p := vendorApp(f)
	k.denied = true
	res, _ := run(t, f, agentproto.RegistryInput{Op: "prepare", Path: p}, Options{})
	if len(res.Errors) != 1 || res.Errors[0].Code != agentproto.ErrCodeDenied {
		t.Errorf("a key that cannot be opened: %+v", res.Errors)
	}
	k.denied = false
	k.valuesErr = ErrDenied
	res, _ = run(t, f, agentproto.RegistryInput{Op: "prepare", Path: p}, Options{})
	if res.Prep == nil || res.Prep.Undeletable == "" {
		t.Errorf("a key whose values cannot be read cannot be deleted: %+v", res.Prep)
	}
	k.valuesErr = nil
	// A value too large to hash is reported with its size and no hash.
	k.set("big", 3, make([]byte, agentproto.RegMaxValueWrite+1))
	name := "big"
	res, _ = run(t, f, agentproto.RegistryInput{Op: "prepare", Path: p, ValueName: &name}, Options{})
	if res.Prep == nil || res.Prep.SHA256 != "" || res.Prep.Size != agentproto.RegMaxValueWrite+1 {
		t.Errorf("%+v", res.Prep)
	}
}

func TestSizeBoundOfASubtreeBackup(t *testing.T) {
	f := newWritable()
	k, p := vendorApp(f)
	for i := 0; i < 60; i++ {
		k.set("value-"+string(rune('a'+i%26))+string(rune('a'+i/26)), 3, make([]byte, 8000))
	}
	res := change(t, f, true, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: p})
	if o := res.Outcomes[0]; o.OK || o.Code != agentproto.OutTooLarge {
		t.Errorf("a subtree over the backup bound: %+v", o)
	}
}
