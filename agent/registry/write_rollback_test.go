package registry

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// What ADR-0067 asks of the agent beyond slice 3: an import that fails puts
// back what it made; a masked value's data is in its backup; a reveal; REG_NONE;
// a preview; the owner and hardening warnings of a prepare.

func importRun(t *testing.T, f *fake, items ...agentproto.RegItem) *agentproto.RegistryResult {
	t.Helper()
	res, _ := run(t, f, agentproto.RegistryInput{Op: "change", Items: items, StopOnError: true}, Options{})
	return res
}

func TestAFailedImportPutsBackWhatItMade(t *testing.T) {
	f := newWritable()
	vendor := []string{"SOFTWARE", "Vendor"}
	app := append(append([]string{}, vendor...), "App")
	denied := append(append([]string{}, vendor...), "Denied")
	f.add(registryrules.HKLM, denied...).denyWrite = true
	f.add(registryrules.HKLM, vendor...).set("Level", registryrules.TypeDWord, dword(1)).set("Gone", registryrules.TypeSZ, str("keep me"))
	f.add(registryrules.HKLM, vendor...).set("ApiToken", registryrules.TypeSZ, str("s3cret"))

	res := importRun(t, f,
		agentproto.RegItem{Action: agentproto.ActCreateKey, Path: vendor, Ensure: true},
		agentproto.RegItem{Action: agentproto.ActCreateKey, Path: app, Ensure: true},
		agentproto.RegItem{Action: agentproto.ActSetValue, Path: vendor, Name: sp("Level"), Type: registryrules.TypeDWord, Data: b64(dword(9))},
		agentproto.RegItem{Action: agentproto.ActSetValue, Path: app, Name: sp("New"), Type: registryrules.TypeDWord, Data: b64(dword(2))},
		agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: vendor, Name: sp("Gone"), Ensure: true},
		agentproto.RegItem{Action: agentproto.ActSetValue, Path: vendor, Name: sp("ApiToken"), Type: registryrules.TypeSZ, Data: b64(str("new"))},
		agentproto.RegItem{Action: agentproto.ActSetValue, Path: denied, Name: sp("x"), Type: registryrules.TypeDWord, Data: b64(dword(1))},
		agentproto.RegItem{Action: agentproto.ActSetValue, Path: vendor, Name: sp("never"), Type: registryrules.TypeDWord, Data: b64(dword(3))},
	)
	codes := make([]string, len(res.Outcomes))
	for i, o := range res.Outcomes {
		codes[i] = o.Code
	}
	if codes[6] != agentproto.OutDenied || codes[7] != agentproto.OutSkipped {
		t.Fatalf("%v", codes)
	}
	// Everything made before the failure is back, from the memory of the run.
	v := f.add(registryrules.HKLM, vendor...)
	if got := v.vals["Level"]; got.typ != registryrules.TypeDWord || string(got.data) != string(dword(1)) {
		t.Errorf("Level: %+v", got)
	}
	if got := v.vals["Gone"]; string(got.data) != string(str("keep me")) {
		t.Errorf("Gone: %+v", got)
	}
	if got := v.vals["ApiToken"]; string(got.data) != string(str("s3cret")) {
		t.Errorf("a masked value is put back with its data: %+v", got)
	}
	if _, ok := v.subs["App"]; ok {
		t.Error("the key the import made is still there")
	}
	// One rollback line for each item that was made, last first; an ensured key
	// that was already there was not made, so is not put back.
	var got []int
	for _, r := range res.Rollbacks {
		if !r.OK {
			t.Errorf("a rollback failed: %+v", r)
		}
		got = append(got, r.I)
	}
	want := []int{5, 4, 3, 2, 1}
	if len(got) != len(want) {
		t.Fatalf("rollbacks %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("rollbacks %v, want %v", got, want)
		}
	}
	// The rollback wrote no backup of its own (the denied item's was written before it was refused), and no second outcome.
	if len(res.Backups) != 6 || len(res.Outcomes) != 8 {
		t.Errorf("%d backups, %d outcomes", len(res.Backups), len(res.Outcomes))
	}
}

func TestAnImportThatSucceedsPutsNothingBack(t *testing.T) {
	f := newWritable()
	res := importRun(t, f, setItem([]string{"SOFTWARE", "Vendor"}, "a", 1), setItem([]string{"SOFTWARE", "Vendor"}, "b", 2))
	if len(res.Rollbacks) != 0 || res.Outcomes[1].Code != agentproto.OutChanged {
		t.Errorf("%+v", res)
	}
	// A change that does not stop on error never puts back.
	f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "Denied").denyWrite = true
	res, _ = run(t, f, agentproto.RegistryInput{Op: "change", Items: []agentproto.RegItem{
		setItem([]string{"SOFTWARE", "Vendor"}, "c", 3), setItem([]string{"SOFTWARE", "Vendor", "Denied"}, "d", 4)}}, Options{})
	if len(res.Rollbacks) != 0 {
		t.Errorf("%+v", res.Rollbacks)
	}
	if _, ok := f.add(registryrules.HKLM, "SOFTWARE", "Vendor").vals["c"]; !ok {
		t.Error("a change that does not stop was put back")
	}
}

func TestARollbackThatCannotBeMadeIsReportedAndTheItemStaysMade(t *testing.T) {
	f := newWritable()
	vendor := []string{"SOFTWARE", "Vendor"}
	denied := append(append([]string{}, vendor...), "Denied")
	f.add(registryrules.HKLM, denied...).denyWrite = true
	f.add(registryrules.HKLM, vendor...).set("a", registryrules.TypeDWord, dword(0))
	calls := 0
	f.onSet = func() {
		calls++
		if calls == 2 { // the first write after the import's first: the rollback's
			f.setErrAll = ErrDenied
		}
	}
	res := importRun(t, f, setItem(vendor, "a", 1), setItem(denied, "b", 2))
	if len(res.Rollbacks) != 1 || res.Rollbacks[0].OK || !strings.Contains(res.Rollbacks[0].Message, "could not be put back") {
		t.Fatalf("%+v", res.Rollbacks)
	}
	if _, ok := f.add(registryrules.HKLM, vendor...).vals["a"]; !ok {
		t.Error("the item that could not be put back is gone")
	}
}

func TestARollbackMayRemoveAKeyItCreatedUnderAProtectedPath(t *testing.T) {
	// Creating HKLM\SOFTWARE\<name> is not protected, deleting it is; the run
	// that made it may remove it again without a step-up of its own.
	f := newWritable()
	denied := []string{"SOFTWARE", "Vendor", "Denied"}
	f.add(registryrules.HKLM, denied...).denyWrite = true
	res := importRun(t, f,
		agentproto.RegItem{Action: agentproto.ActCreateKey, Path: []string{"SOFTWARE", "FreshKey"}, Ensure: true},
		setItem(denied, "x", 1))
	if len(res.Rollbacks) != 1 || !res.Rollbacks[0].OK {
		t.Fatalf("%+v", res.Rollbacks)
	}
	if _, ok := f.add(registryrules.HKLM, "SOFTWARE").subs["FreshKey"]; ok {
		t.Error("the key is still there")
	}
}

func TestMaskedValuesCarryTheirDataInBackups(t *testing.T) {
	f := newWritable()
	k := f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "K")
	k.set("Password", registryrules.TypeSZ, str("pw"))
	res := change(t, f, false, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: []string{"SOFTWARE", "Vendor", "K"}})
	v := res.Backups[0].Tree[0].Values[0]
	if !v.Masked || v.Data != b64(str("pw")) {
		t.Fatalf("%+v", v)
	}
	// Undo from the data in the backup puts the masked value back.
	back := res.Backups[0]
	inv, err := agentproto.InverseItem(agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: back.Path}, back, nil, false)
	if err != nil || inv.Tree[0].Values[0].Masked {
		t.Fatalf("%+v %v", inv, err)
	}
	res = change(t, f, false, inv)
	if !res.Outcomes[0].OK || string(f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "K").vals["Password"].data) != string(str("pw")) {
		t.Errorf("%+v", res.Outcomes[0])
	}
}

func TestAnItemStillHoldingAReferenceIsNotRun(t *testing.T) {
	f := newWritable()
	it := agentproto.RegItem{Action: agentproto.ActSetValue, Path: []string{"SOFTWARE", "Vendor"}, Name: sp("ApiToken"), Type: registryrules.TypeSZ,
		DataRef: "00000000-0000-0000-0000-000000000001"}
	res, _ := run(t, f, agentproto.RegistryInput{Op: "change", Items: []agentproto.RegItem{it}}, Options{})
	if len(res.Errors) != 1 || len(res.Outcomes) != 0 || len(res.Backups) != 0 {
		t.Fatalf("%+v", res)
	}
	if _, ok := f.add(registryrules.HKLM, "SOFTWARE", "Vendor").vals["ApiToken"]; ok {
		t.Error("an unresolved item wrote")
	}
}

func TestRevealSendsOnlyAMaskedValueOnce(t *testing.T) {
	f := newWritable()
	k := f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "App")
	k.set("ApiToken", registryrules.TypeSZ, str("s3cret")).set("Level", registryrules.TypeDWord, dword(1))
	in := func(name string) agentproto.RegistryInput {
		return agentproto.RegistryInput{Op: "reveal", Path: []string{"SOFTWARE", "Vendor", "App"}, ValueName: sp(name)}
	}
	res, _ := run(t, f, in("ApiToken"), Options{})
	if len(res.Values) != 1 || !res.Values[0].Masked || res.Values[0].Base64 != b64(str("s3cret")) || res.Values[0].Text != nil {
		t.Fatalf("%+v", res.Values)
	}
	// A value that is not masked is read, not revealed; a missing one is not found.
	res, _ = run(t, f, in("Level"), Options{})
	if len(res.Values) != 0 || len(res.Errors) != 1 || !strings.Contains(res.Errors[0].Message, "not masked") {
		t.Errorf("%+v", res)
	}
	res, _ = run(t, f, in("Nope"), Options{})
	if len(res.Errors) != 1 || res.Errors[0].Code != agentproto.ErrCodeNotFound {
		t.Errorf("%+v", res.Errors)
	}
	// A plain value read of the masked value shows no data.
	res, _ = run(t, f, agentproto.RegistryInput{Op: "value", Path: []string{"SOFTWARE", "Vendor", "App"}, ValueName: sp("ApiToken")}, Options{})
	if !res.Values[0].Masked || res.Values[0].Base64 != "" || res.Values[0].Text != nil {
		t.Errorf("%+v", res.Values[0])
	}
}

func TestRegNoneIsWrittenBackedUpAndPutBack(t *testing.T) {
	f := newWritable()
	app := []string{"SOFTWARE", "Vendor"}
	res := change(t, f, false, agentproto.RegItem{Action: agentproto.ActSetValue, Path: app, Name: sp("none"), Type: registryrules.TypeNone, Data: b64([]byte{1, 2, 3})})
	if !res.Outcomes[0].OK || f.add(registryrules.HKLM, app...).vals["none"].typ != registryrules.TypeNone {
		t.Fatalf("%+v", res.Outcomes[0])
	}
	res = change(t, f, false, agentproto.RegItem{Action: agentproto.ActSetValue, Path: app, Name: sp("none"), Type: registryrules.TypeDWord, Data: b64(dword(1))})
	if !res.Outcomes[0].OK || res.Backups[0].Type != registryrules.TypeNone || res.Backups[0].Data != b64([]byte{1, 2, 3}) {
		t.Errorf("%+v %+v", res.Outcomes[0], res.Backups[0])
	}
}

type fakeOwners struct {
	asked  [][]OwnerValue
	answer func(OwnerValue) OwnerAnswer
	note   string
}

func (o *fakeOwners) read(v []OwnerValue) ([]OwnerAnswer, string) {
	o.asked = append(o.asked, v)
	if o.answer == nil {
		return nil, o.note
	}
	out := make([]OwnerAnswer, len(v))
	for i, x := range v {
		out[i] = o.answer(x)
	}
	return out, ""
}

const manifestJSON = `{"formatVersion":1,"modules":{"autoplay":{"intent":"x","settings":{"autoplay":{"store":"registry","path":"HKLM\\SOFTWARE\\Vendor\\App","name":"Level","before":null}}},
"smb":{"settings":{"smb1":{"store":"service","path":"","name":"mrxsmb10"}}}}}`

func TestPrepareWarnsOfAnOwnerAndOfHardening(t *testing.T) {
	f := newWritable()
	app := []string{"SOFTWARE", "Vendor", "App"}
	f.add(registryrules.HKLM, app...).set("Level", registryrules.TypeDWord, dword(1)).set("Other", registryrules.TypeDWord, dword(1))
	owners := &fakeOwners{answer: func(v OwnerValue) OwnerAnswer {
		if v.Name == "Level" {
			return OwnerAnswer{Result: "owner", Owner: "group_policy", Policy: "Corp baseline"}
		}
		return OwnerAnswer{Result: "none"}
	}}
	o := Options{Owners: owners.read, Manifest: func() ([]byte, error) { return []byte(manifestJSON), nil }}
	prep := func(name string) *agentproto.RegPrep {
		in := agentproto.RegistryInput{Op: "prepare", Path: app}
		if name != "" {
			in.ValueName = sp(name)
		}
		res, _ := run(t, f, in, o)
		return res.Prep
	}
	p := prep("Level")
	if p.Owner == nil || p.Owner.Result != "owner" || p.Owner.Owner != "group_policy" || p.Owner.Policy != "Corp baseline" || p.Hardening != "autoplay" {
		t.Fatalf("%+v %+v", p, p.Owner)
	}
	if got := owners.asked[0]; len(got) != 1 || got[0].Path != `HKLM\SOFTWARE\Vendor\App` || got[0].Name != "Level" {
		t.Errorf("asked %+v", got)
	}
	if p := prep("Other"); p.Owner == nil || p.Owner.Result != "none" || p.Hardening != "" {
		t.Errorf("%+v %+v", p, p.Owner)
	}
	// A key: the values under it are asked, and the worst answer shows.
	p = prep("")
	if p.Owner == nil || p.Owner.Result != "owner" || p.Owner.Owned != 1 || p.Owner.Asked != 2 || p.Hardening != "autoplay" {
		t.Errorf("%+v %+v", p, p.Owner)
	}
	// A value that is not there yet can still be one a policy sets.
	p = prep("Later")
	if p.Exists || p.Owner == nil {
		t.Errorf("%+v", p)
	}
	// Where the reader cannot answer, the owner cannot be told, with the note.
	owners.answer, owners.note = nil, "The ownership reader cannot run here."
	p = prep("Level")
	if p.Owner == nil || p.Owner.Result != "cannot_tell" || !strings.Contains(p.Owner.Note, "cannot run") {
		t.Errorf("%+v", p.Owner)
	}
	// No reader at all: cannot tell too; and no warning for a key outside HKLM.
	res, _ := run(t, f, agentproto.RegistryInput{Op: "prepare", Path: app, ValueName: sp("Level")}, Options{})
	if res.Prep.Owner == nil || res.Prep.Owner.Result != "cannot_tell" {
		t.Errorf("%+v", res.Prep)
	}
	f.add(registryrules.HKU, ".DEFAULT", "Software").set("v", registryrules.TypeDWord, dword(1))
	res, _ = run(t, f, agentproto.RegistryInput{Op: "prepare", Hive: "HKU", Path: []string{".DEFAULT", "Software"}, ValueName: sp("v")}, o)
	if res.Prep.Owner != nil || res.Prep.Hardening != "" {
		t.Errorf("a warning outside HKLM: %+v", res.Prep)
	}
}

func TestPrepareCanLeaveOutItsWarnings(t *testing.T) {
	f := newWritable()
	app := []string{"SOFTWARE", "Vendor", "App"}
	f.add(registryrules.HKLM, app...).set("Level", registryrules.TypeDWord, dword(1))
	owners := &fakeOwners{answer: func(OwnerValue) OwnerAnswer { return OwnerAnswer{Result: "owner"} }}
	o := Options{Owners: owners.read, Manifest: func() ([]byte, error) { return []byte(manifestJSON), nil }}
	res, _ := run(t, f, agentproto.RegistryInput{Op: "prepare", Path: app, ValueName: sp("Level"), SkipWarnings: true}, o)
	if res.Prep == nil || !res.Prep.Exists || res.Prep.Owner != nil || res.Prep.Hardening != "" || len(owners.asked) != 0 {
		t.Errorf("%+v asked %d times", res.Prep, len(owners.asked))
	}
}

func TestHardeningModuleMatchesValuesAndKeys(t *testing.T) {
	m := []byte(manifestJSON)
	cases := []struct {
		base string
		name *string
		want string
	}{
		{`HKLM\SOFTWARE\Vendor\App`, sp("level"), "autoplay"},
		{`HKLM\SOFTWARE\Vendor\App`, sp("Other"), ""},
		{`HKLM\SOFTWARE\Vendor`, nil, "autoplay"},
		{`HKLM\SOFTWARE\Vendor\App\Sub`, nil, ""},
		{`HKLM\SOFTWARE\Vendors`, nil, ""},
	}
	for _, c := range cases {
		if got := HardeningModule(m, c.base, c.name); got != c.want {
			t.Errorf("%s %v: %q, want %q", c.base, c.name, got, c.want)
		}
	}
	if HardeningModule([]byte("not json"), `HKLM\x`, nil) != "" {
		t.Error("a manifest that does not decode names a module")
	}
}

func TestPreviewComparesEachOperationWithTheComputer(t *testing.T) {
	f := newWritable()
	vendor := []string{"SOFTWARE", "Vendor"}
	app := append(append([]string{}, vendor...), "App")
	k := f.add(registryrules.HKLM, app...)
	k.set("Same", registryrules.TypeDWord, dword(1)).set("Diff", registryrules.TypeDWord, dword(1)).set("Gone", registryrules.TypeSZ, str("x"))
	k.set("ApiToken", registryrules.TypeSZ, str("old"))
	f.add(registryrules.HKLM, vendor...).subs["Old"] = &fnode{name: "Old", kernel: `\REGISTRY\MACHINE\SOFTWARE\Vendor\Old`, subs: map[string]*fnode{}, vals: map[string]fval{}}
	setP := func(name string, typ uint32, data []byte) agentproto.RegPreviewItem {
		return agentproto.RegPreviewItem{Action: agentproto.ActSetValue, Path: app, Name: sp(name), Type: typ, SHA256: agentproto.DataSHA256(data)}
	}
	items := []agentproto.RegPreviewItem{
		{Action: agentproto.ActCreateKey, Path: vendor},
		{Action: agentproto.ActCreateKey, Path: append(append([]string{}, vendor...), "Fresh")},
		setP("Same", registryrules.TypeDWord, dword(1)),
		setP("Diff", registryrules.TypeDWord, dword(2)),
		setP("New", registryrules.TypeDWord, dword(3)),
		setP("ApiToken", registryrules.TypeSZ, str("new")),
		{Action: agentproto.ActDeleteValue, Path: app, Name: sp("Gone")},
		{Action: agentproto.ActDeleteValue, Path: app, Name: sp("Absent")},
		{Action: agentproto.ActDeleteKey, Path: append(append([]string{}, vendor...), "Old")},
		{Action: agentproto.ActDeleteKey, Path: append(append([]string{}, vendor...), "Nope")},
		{Action: agentproto.ActSetValue, Path: []string{"SOFTWARE", "Missing", "Deep"}, Name: sp("v"), Type: registryrules.TypeDWord, SHA256: agentproto.DataSHA256(dword(1))},
		{Action: agentproto.ActCreateKey, Path: []string{"SOFTWARE", "Microsoft", "Windows", "CurrentVersion", "Run", "Sub"}},
		{Action: agentproto.ActCreateKey, Path: []string{"SAM", "SAM", "X"}},
	}
	owners := &fakeOwners{answer: func(v OwnerValue) OwnerAnswer {
		if v.Name == "Diff" {
			return OwnerAnswer{Result: "owner", Owner: "group_policy", Policy: "Corp"}
		}
		return OwnerAnswer{Result: "cannot_tell", Reasons: []string{"mdm"}}
	}}
	res, _ := run(t, f, agentproto.RegistryInput{Op: "preview", Preview: items}, Options{Owners: owners.read, Manifest: func() ([]byte, error) { return []byte(manifestJSON), nil }})
	if len(res.Diffs) != len(items) || len(res.Backups)+len(res.Outcomes) != 0 {
		t.Fatalf("%d lines for %d items, %d backups", len(res.Diffs), len(items), len(res.Backups))
	}
	want := []string{"unchanged", "added", "unchanged", "changed", "added", "changed", "deleted", "unchanged", "deleted", "unchanged", "added", "added", "refused"}
	for i, d := range res.Diffs {
		if d.State != want[i] || d.I != i {
			t.Errorf("item %d: %+v, want %s", i, d, want[i])
		}
	}
	if d := res.Diffs[3]; d.Owner != "owner" || d.Policy != "Corp" || d.Type != registryrules.TypeDWord || d.Size != 4 {
		t.Errorf("Diff: %+v", d)
	}
	if d := res.Diffs[5]; !strings.Contains(d.State, "changed") || d.Owner != "cannot_tell" {
		t.Errorf("a masked value is compared by its hash: %+v", d)
	}
	if res.Diffs[3].Hardening != "" || !res.Diffs[11].Protected {
		t.Errorf("%+v %+v", res.Diffs[3], res.Diffs[11])
	}
	// The values that would not change are not asked about, and the reader runs once.
	if len(owners.asked) != 1 {
		t.Fatalf("the reader ran %d times", len(owners.asked))
	}
	for _, a := range owners.asked[0] {
		if a.Name == "Same" || a.Name == "Absent" {
			t.Errorf("asked about a value that would not change: %+v", a)
		}
	}
}

func TestPreviewStopsAtItsTimeBudget(t *testing.T) {
	f := newWritable()
	items := []agentproto.RegPreviewItem{{Action: agentproto.ActCreateKey, Path: []string{"SOFTWARE", "A"}}, {Action: agentproto.ActCreateKey, Path: []string{"SOFTWARE", "B"}}}
	calls := 0
	now := func() time.Time {
		calls++
		return time.Date(2026, 12, 3, 9, 0, calls*20, 0, time.UTC)
	}
	res, _ := run(t, f, agentproto.RegistryInput{Op: "preview", Preview: items}, Options{Now: now, SearchBudget: 30 * time.Second})
	if len(res.Diffs) != 2 || res.Diffs[1].State != "unknown" || !strings.Contains(res.Diffs[1].Message, "ran out") {
		t.Errorf("%+v", res.Diffs)
	}
}
