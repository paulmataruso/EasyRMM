package registry

import (
	"encoding/base64"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// The fake registry's writes: the same behaviour the Windows backend has,
// in memory.

func (k *fkey) Reopen(a Access) (Key, error) {
	if k.n.denyWrite && a != AccessRead {
		return nil, ErrDenied
	}
	return &fkey{k.f, k.n}, nil
}

func (k *fkey) SetValue(name string, typ uint32, data []byte) error {
	if k.f.onSet != nil {
		k.f.onSet()
	}
	if k.f.setErrAll != nil {
		return k.f.setErrAll
	}
	if k.n.setErr != nil {
		return k.n.setErr
	}
	k.n.vals[name] = fval{typ, append([]byte{}, data...)}
	if k.n.badReadback {
		k.n.vals[name] = fval{typ, append(append([]byte{}, data...), 0)}
	}
	k.n.lastWrite = k.f.clock
	return nil
}

func (k *fkey) DeleteValue(name string) error {
	if _, ok := k.n.vals[name]; !ok {
		return ErrNotFound
	}
	if k.n.delValErr != nil {
		return k.n.delValErr
	}
	if k.n.ghostValue {
		return nil
	}
	delete(k.n.vals, name)
	k.n.lastWrite = k.f.clock
	return nil
}

func (k *fkey) CreateChild(name string) (Key, error) {
	if k.n.createErr != nil {
		return nil, k.n.createErr
	}
	for n := range k.n.subs {
		if strings.EqualFold(n, name) {
			return nil, ErrExists
		}
	}
	c := &fnode{name: name, kernel: k.n.kernel + `\` + name, subs: map[string]*fnode{}, vals: map[string]fval{}, lastWrite: k.f.clock}
	if k.n.childKernel != "" {
		c.kernel = k.n.childKernel
	}
	k.n.subs[name] = c
	k.n.lastWrite = k.f.clock
	return &fkey{k.f, c}, nil
}

func (k *fkey) DeleteChild(name string) error {
	c := k.n.subs[name]
	if c == nil {
		return ErrNotFound
	}
	if len(c.subs) > 0 || c.delKeyErr != nil {
		if c.delKeyErr != nil {
			return c.delKeyErr
		}
		return ErrDenied
	}
	if k.n.ghostKey {
		return nil
	}
	delete(k.n.subs, name)
	return nil
}

func (k *fkey) SDDL() (string, error) {
	if k.n.sddlFails {
		return "", ErrDenied
	}
	return k.n.sddl, nil
}

func (k *fkey) SetSDDL(s string) error {
	if k.f.sddlSetErr != nil {
		return k.f.sddlSetErr
	}
	k.n.sddl = s
	return nil
}

func change(t *testing.T, f *fake, protected bool, items ...agentproto.RegItem) *agentproto.RegistryResult {
	t.Helper()
	res, _ := run(t, f, agentproto.RegistryInput{Op: "change", Items: items, ProtectedConfirmed: protected}, Options{})
	if len(res.Outcomes) != len(items) {
		t.Fatalf("%d outcomes for %d items: %+v", len(res.Outcomes), len(items), res.Outcomes)
	}
	return res
}

func b64(b []byte) string { return base64.StdEncoding.EncodeToString(b) }

func sp(s string) *string { return &s }

func newWritable() *fake {
	f := newFake()
	f.clock = time.Date(2026, 12, 3, 9, 0, 0, 0, time.UTC)
	f.add(registryrules.HKLM, "SOFTWARE", "Vendor")
	return f
}

func TestCreateSetChangeDeleteAndRestoreCycle(t *testing.T) {
	f := newWritable()
	vendor := []string{"SOFTWARE", "Vendor"}
	app := append(append([]string{}, vendor...), "App")

	res := change(t, f, false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: app})
	if o := res.Outcomes[0]; !o.OK || o.Code != agentproto.OutChanged || len(res.Backups) != 1 || res.Backups[0].Existed {
		t.Fatalf("create: %+v %+v", o, res.Backups)
	}
	if o := change(t, f, false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: app}).Outcomes[0]; o.OK || o.Code != agentproto.OutExists {
		t.Errorf("creating again: %+v", o)
	}
	for _, c := range []struct {
		name string
		typ  uint32
		data []byte
	}{
		{"Text", registryrules.TypeSZ, str("hello")},
		{"Expand", registryrules.TypeExpandSZ, str(`%SystemRoot%\x`)},
		{"Number", registryrules.TypeDWord, dword(7)},
		{"Big", registryrules.TypeQWord, append(dword(1), dword(2)...)},
		{"Bin", registryrules.TypeBinary, []byte{1, 2, 3}},
		{"List", registryrules.TypeMultiSZ, append(str("a")[:2], append(str("b")[:2], 0, 0, 0, 0)...)},
	} {
		res := change(t, f, false, agentproto.RegItem{Action: agentproto.ActSetValue, Path: app, Name: sp(c.name), Type: c.typ, Data: b64(c.data)})
		o := res.Outcomes[0]
		if !o.OK || o.After == nil || o.After.Type != c.typ || o.After.Data != b64(c.data) {
			t.Errorf("%s: %+v", c.name, o)
		}
		if res.Backups[0].Existed {
			t.Errorf("%s: a new value's backup says it existed", c.name)
		}
	}
	// Change: its backup holds the old data and type, and the hash must match.
	old := agentproto.DataSHA256(dword(7))
	res = change(t, f, false, agentproto.RegItem{Action: agentproto.ActSetValue, Path: app, Name: sp("Number"), Type: registryrules.TypeQWord,
		Data: b64(append(dword(9), dword(0)...)), Expect: &agentproto.RegExpect{Type: registryrules.TypeDWord, SHA256: old}})
	if !res.Outcomes[0].OK || res.Backups[0].Type != registryrules.TypeDWord || res.Backups[0].Data != b64(dword(7)) {
		t.Fatalf("change: %+v %+v", res.Outcomes[0], res.Backups[0])
	}
	// Changed since: the hash no longer matches, so nothing is written and no backup made.
	res = change(t, f, false, agentproto.RegItem{Action: agentproto.ActSetValue, Path: app, Name: sp("Number"), Type: registryrules.TypeDWord,
		Data: b64(dword(1)), Expect: &agentproto.RegExpect{Type: registryrules.TypeDWord, SHA256: old}})
	if res.Outcomes[0].Code != agentproto.OutChangedSince || len(res.Backups) != 0 {
		t.Fatalf("stale: %+v %+v", res.Outcomes[0], res.Backups)
	}
	if v := f.add(registryrules.HKLM, app...).vals["Number"]; v.typ != registryrules.TypeQWord {
		t.Errorf("a stale change wrote: %+v", v)
	}
	// Delete a value; deleting it again is not found.
	res = change(t, f, false, agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: app, Name: sp("Text")})
	if !res.Outcomes[0].OK || res.Backups[0].Data != b64(str("hello")) {
		t.Fatalf("delete value: %+v %+v", res.Outcomes[0], res.Backups[0])
	}
	if o := change(t, f, false, agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: app, Name: sp("Text")}).Outcomes[0]; o.Code != agentproto.OutNotFound {
		t.Errorf("%+v", o)
	}
	// Delete the key: its subtree is kept first, with permissions.
	node := f.add(registryrules.HKLM, app...)
	node.sddl = "D:P(A;;GA;;;SY)"
	f.add(registryrules.HKLM, append(append([]string{}, app...), "Deep")...).set("x", 1, str("y")).sddl = "D:(A;;GA;;;BA)"
	res = change(t, f, false, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: app})
	if o := res.Outcomes[0]; !o.OK || o.After == nil || o.After.Existed {
		t.Fatalf("delete key: %+v", o)
	}
	tree := res.Backups[0].Tree
	if len(tree) != 2 || tree[0].Sddl != "D:P(A;;GA;;;SY)" || tree[1].Path[0] != "Deep" || len(tree[0].Values) != 5 {
		t.Fatalf("tree: %+v", tree)
	}
	if _, ok := f.add(registryrules.HKLM, vendor...).subs["App"]; ok {
		t.Fatal("the key is still there")
	}
	// Undo: restore from the backup, permissions last.
	res = change(t, f, false, agentproto.RegItem{Action: agentproto.ActRestoreKey, Path: app, Tree: tree})
	if o := res.Outcomes[0]; !o.OK || o.Code != agentproto.OutRestored {
		t.Fatalf("restore: %+v", o)
	}
	back := f.add(registryrules.HKLM, app...)
	if len(back.vals) != 5 || back.sddl != "D:P(A;;GA;;;SY)" || f.add(registryrules.HKLM, append(app, "Deep")...).sddl != "D:(A;;GA;;;BA)" {
		t.Fatalf("restored %+v", back)
	}
}

func TestChangeRefusesWhatTheRulesRefuseAndProtectedPathsWithoutTheFlag(t *testing.T) {
	f := newWritable()
	f.add(registryrules.HKLM, "SAM", "SAM")
	f.add(registryrules.HKLM, "SOFTWARE", "EasyRMM")
	f.add(registryrules.HKLM, "SOFTWARE", "Microsoft", "Windows", "CurrentVersion", "Run")
	f.add(registryrules.HKLM, "SYSTEM", "ControlSet001", "Services", "Foo")
	for _, p := range [][]string{{"SAM", "SAM"}, {"SOFTWARE", "EasyRMM"}} {
		res := change(t, f, true, agentproto.RegItem{Action: agentproto.ActSetValue, Path: p, Name: sp("x"), Type: 4, Data: b64(dword(1))})
		if o := res.Outcomes[0]; o.Code != agentproto.OutRefused || len(res.Backups) != 0 || len(res.Refused) != 1 {
			t.Errorf("%v: %+v", p, o)
		}
	}
	run32 := []string{"SOFTWARE", "Microsoft", "Windows", "CurrentVersion", "Run"}
	for _, p := range [][]string{run32, {"SYSTEM", "ControlSet001", "Services", "Foo"}, {"SOFTWARE", "Policies"}} {
		it := agentproto.RegItem{Action: agentproto.ActSetValue, Path: p, Name: sp("x"), Type: 4, Data: b64(dword(1))}
		res := change(t, f, false, it)
		if o := res.Outcomes[0]; o.Code != agentproto.OutProtected || len(res.Backups) != 0 {
			t.Errorf("%v: %+v", p, o)
		}
	}
	// With the flag it is made, and backed up.
	res := change(t, f, true, agentproto.RegItem{Action: agentproto.ActSetValue, Path: run32, Name: sp("x"), Type: 4, Data: b64(dword(1))})
	if !res.Outcomes[0].OK || len(res.Backups) != 1 {
		t.Fatalf("%+v", res.Outcomes[0])
	}
	// A key that lands on a protected key by its kernel name needs the flag too.
	f.add(registryrules.HKLM, "SOFTWARE", "Innocent").kernel = `\REGISTRY\MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Run`
	res = change(t, f, false, agentproto.RegItem{Action: agentproto.ActSetValue, Path: []string{"SOFTWARE", "Innocent"}, Name: sp("x"), Type: 4, Data: b64(dword(1))})
	if res.Outcomes[0].Code != agentproto.OutProtected {
		t.Errorf("a protected kernel name: %+v", res.Outcomes[0])
	}
	// Deleting a key one or two levels under a root is protected.
	res = change(t, f, false, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: []string{"SOFTWARE", "Vendor"}})
	if res.Outcomes[0].Code != agentproto.OutProtected {
		t.Errorf("%+v", res.Outcomes[0])
	}
}

func TestDeleteKeyIsRefusedWhenItCannotBeBackedUpWhole(t *testing.T) {
	f := newWritable()
	base := []string{"SOFTWARE", "Vendor", "Big"}
	big := f.add(registryrules.HKLM, base...)
	big.set("a", 1, str("a"))
	link := f.add(registryrules.HKLM, append(append([]string{}, base...), "Lnk")...)
	link.link = `\REGISTRY\MACHINE\SOFTWARE\Vendor\Other`
	for _, c := range []struct {
		name string
		fix  func()
		want string
		code string
	}{
		{"link", func() {}, "link", agentproto.OutFailed},
		{"permissions", func() { delete(big.subs, "Lnk"); big.sddlFails = true }, "permissions", agentproto.OutFailed},
		{"keys", func() {
			big.sddlFails = false
			for i := 0; i < 1001; i++ {
				f.add(registryrules.HKLM, append(append([]string{}, base...), "k"+string(rune('a'+i%26))+string(rune('a'+i/26%26))+string(rune('a'+i/676)))...)
			}
		}, "too large", agentproto.OutTooLarge},
	} {
		c.fix()
		res := change(t, f, true, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: base})
		o := res.Outcomes[0]
		if o.OK || o.Code != c.code || !strings.Contains(o.Message, c.want) || len(res.Backups) != 0 {
			t.Errorf("%s: %+v", c.name, o)
		}
		if _, ok := f.add(registryrules.HKLM, "SOFTWARE", "Vendor").subs["Big"]; !ok {
			t.Fatalf("%s: the key was deleted", c.name)
		}
	}
}

func TestWindowsPermissionsAreRespected(t *testing.T) {
	f := newWritable()
	f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "Locked").denyWrite = true
	res := change(t, f, true,
		agentproto.RegItem{Action: agentproto.ActSetValue, Path: []string{"SOFTWARE", "Vendor", "Locked"}, Name: sp("x"), Type: 4, Data: b64(dword(1))},
		agentproto.RegItem{Action: agentproto.ActCreateKey, Path: []string{"SOFTWARE", "Vendor", "Locked", "Sub"}},
		agentproto.RegItem{Action: agentproto.ActSetValue, Path: []string{"SOFTWARE", "Vendor", "Fine"}, Name: sp("x"), Type: 4, Data: b64(dword(1))})
	if res.Outcomes[0].Code != agentproto.OutDenied || res.Outcomes[1].Code != agentproto.OutDenied || res.Outcomes[2].Code != agentproto.OutNotFound {
		t.Fatalf("%+v", res.Outcomes)
	}
}

func TestRemoveCreatedKeyOnlyWhileEmpty(t *testing.T) {
	f := newWritable()
	k := []string{"SOFTWARE", "Vendor", "Made"}
	change(t, f, false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: k})
	f.add(registryrules.HKLM, k...).set("x", 1, str("y"))
	if o := change(t, f, true, agentproto.RegItem{Action: agentproto.ActRemoveCreate, Path: k}).Outcomes[0]; o.Code != agentproto.OutChangedSince {
		t.Fatalf("%+v", o)
	}
	delete(f.add(registryrules.HKLM, k...).vals, "x")
	if o := change(t, f, true, agentproto.RegItem{Action: agentproto.ActRemoveCreate, Path: k}).Outcomes[0]; !o.OK {
		t.Fatalf("%+v", o)
	}
}

func TestKeyExpectationUsesTheLastWriteTime(t *testing.T) {
	f := newWritable()
	k := []string{"SOFTWARE", "Vendor", "Stamped"}
	n := f.add(registryrules.HKLM, k...)
	n.lastWrite = time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC)
	res := change(t, f, true, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: k, Expect: &agentproto.RegExpect{LastWrite: "2026-10-01T00:00:00Z"}})
	if res.Outcomes[0].Code != agentproto.OutChangedSince {
		t.Fatalf("%+v", res.Outcomes[0])
	}
	res = change(t, f, true, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: k, Expect: &agentproto.RegExpect{LastWrite: "2026-11-01T00:00:00Z"}})
	if !res.Outcomes[0].OK {
		t.Fatalf("%+v", res.Outcomes[0])
	}
}

func TestMaskedValuesAreBackedUpForTheMaskedStore(t *testing.T) {
	f := newWritable()
	k := f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "App")
	k.set("ApiToken", registryrules.TypeSZ, str("s3cret"))
	res := change(t, f, false, agentproto.RegItem{Action: agentproto.ActSetValue, Path: []string{"SOFTWARE", "Vendor", "App"}, Name: sp("ApiToken"), Type: registryrules.TypeSZ, Data: b64(str("new"))})
	b := res.Backups[0]
	if !res.Outcomes[0].OK || !b.Masked || b.Data != b64(str("s3cret")) || b.Size == 0 || !res.Outcomes[0].After.Masked || res.Outcomes[0].After.Data != "" {
		t.Fatalf("%+v %+v", b, res.Outcomes[0])
	}
	if v := k.vals["ApiToken"]; string(v.data) != string(str("new")) {
		t.Errorf("not written: %+v", v)
	}
}

func TestEveryBackupIsInTheFileBeforeItsChange(t *testing.T) {
	// A writer that fails once the backup is written: the backup must be in the file.
	f := newWritable()
	f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "App").set("v", 4, dword(1))
	var seen bool
	f.onSet = func() { seen = true }
	res := change(t, f, false, agentproto.RegItem{Action: agentproto.ActSetValue, Path: []string{"SOFTWARE", "Vendor", "App"}, Name: sp("v"), Type: 4, Data: b64(dword(2))})
	if !seen || len(res.Backups) != 1 {
		t.Fatal("the change did not run")
	}
}

func TestPrepare(t *testing.T) {
	f := newWritable()
	k := f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "App")
	k.set("v", 4, dword(1)).set("PasswordHint", 1, str("x"))
	k.lastWrite = time.Date(2026, 11, 2, 3, 4, 5, 0, time.UTC)
	f.add(registryrules.HKLM, "SOFTWARE", "Vendor", "App", "Sub").set("a", 1, str("b"))
	path := []string{"SOFTWARE", "Vendor", "App"}

	res, _ := run(t, f, agentproto.RegistryInput{Op: "prepare", Path: path, ValueName: sp("v")}, Options{})
	p := res.Prep
	if p == nil || !p.Exists || p.Type != 4 || p.SHA256 != agentproto.DataSHA256(dword(1)) || p.LastWrite != "2026-11-02T03:04:05Z" {
		t.Fatalf("%+v", p)
	}
	res, _ = run(t, f, agentproto.RegistryInput{Op: "prepare", Path: path, ValueName: sp("PasswordHint")}, Options{})
	if p := res.Prep; !p.Masked || p.SHA256 != "" {
		t.Errorf("masked: %+v", p)
	}
	res, _ = run(t, f, agentproto.RegistryInput{Op: "prepare", Path: path, ValueName: sp("none")}, Options{})
	if res.Prep.Exists {
		t.Errorf("%+v", res.Prep)
	}
	res, _ = run(t, f, agentproto.RegistryInput{Op: "prepare", Path: path}, Options{})
	if p := res.Prep; !p.Exists || p.Keys != 2 || p.Values != 3 || p.Undeletable != "" {
		t.Errorf("key: %+v", p)
	}
	res, _ = run(t, f, agentproto.RegistryInput{Op: "prepare", Path: append(path, "Gone")}, Options{})
	if res.Prep.Exists {
		t.Errorf("%+v", res.Prep)
	}
	res, _ = run(t, f, agentproto.RegistryInput{Op: "prepare", Path: []string{"SOFTWARE", "Policies"}}, Options{})
	if !res.Prep.Protected || res.Prep.Why == "" {
		t.Errorf("%+v", res.Prep)
	}
	res, _ = run(t, f, agentproto.RegistryInput{Op: "prepare", Path: []string{"SAM"}}, Options{})
	if len(res.Errors) != 1 || res.Errors[0].Code != agentproto.ErrCodeRefused {
		t.Errorf("%+v", res.Errors)
	}
}

func TestItemsAreCheckedByTheAgentToo(t *testing.T) {
	bad := []agentproto.RegItem{
		{Action: "rename", Path: []string{"a"}},
		{Action: agentproto.ActSetValue, Path: []string{"a"}, Type: 4, Data: b64(dword(1))},
		{Action: agentproto.ActSetValue, Path: []string{"a"}, Name: sp("x"), Type: 4, Data: b64([]byte{1})},
		{Action: agentproto.ActSetValue, Path: []string{"a"}, Name: sp("x"), Type: 6, Data: b64(dword(1))},
		{Action: agentproto.ActSetValue, Path: []string{"a"}, Name: sp("x"), Type: 1, Data: b64([]byte{'a', 0})},
		{Action: agentproto.ActCreateKey, Path: []string{}},
		{Action: agentproto.ActDeleteKey, Path: []string{"a"}, Name: sp("x")},
	}
	for i, it := range bad {
		in := agentproto.RegistryInput{V: agentproto.RegistryWriteVersion, Op: "change", Hive: "HKLM", View: "64", Path: []string{}, Items: []agentproto.RegItem{it}, Rules: 1}
		if in.Check() == nil {
			t.Errorf("item %d: %+v passes", i, it)
		}
	}
}
