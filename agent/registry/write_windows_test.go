//go:build windows

package registry

import (
	"bytes"
	"encoding/base64"
	"errors"
	"slices"
	"strings"
	"testing"

	"golang.org/x/sys/windows/registry"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// The registry editor's writes on a real Windows (ADR-0067, Writes): every
// type, create, change, delete, undo from the backup, permissions, the
// protected and refused paths, and the 32-bit view. Everything happens under
// a random key below HKLM\SOFTWARE that is removed when the test ends.

func wchange(t *testing.T, be Backend, view string, protected bool, items ...agentproto.RegItem) *agentproto.RegistryResult {
	t.Helper()
	in := agentproto.RegistryInput{V: agentproto.RegistryWriteVersion, Op: "change", Hive: "HKLM", View: view, Path: []string{}, Items: items, Rules: registryrules.Version, ProtectedConfirmed: protected}
	if err := in.Check(); err != nil {
		t.Fatal(err)
	}
	return wchangeInput(t, be, in)
}

// wchangeInput runs a change input and decodes its result.
func wchangeInput(t *testing.T, be Backend, in agentproto.RegistryInput) *agentproto.RegistryResult {
	t.Helper()
	items := in.Items
	var out bytes.Buffer
	if err := Run(in, be, &out, Options{AgentVersion: "test"}); err != nil {
		t.Fatal(err)
	}
	res, err := agentproto.ParseRegistryLines(agentproto.SplitResultLines(out.Bytes()))
	if err != nil || res.End == nil || len(res.Outcomes) != len(items) {
		t.Fatalf("%v\n%s", err, out.String())
	}
	return res
}

func rawOf(t *testing.T, base, name string) (uint32, []byte, bool) {
	t.Helper()
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, base, registry.QUERY_VALUE)
	if err != nil {
		return 0, nil, false
	}
	defer k.Close()
	n, typ, err := k.GetValue(name, nil)
	if err != nil && !errors.Is(err, registry.ErrShortBuffer) {
		return 0, nil, false
	}
	buf := make([]byte, n)
	if n > 0 {
		if _, typ, err = k.GetValue(name, buf); err != nil {
			t.Fatal(err)
		}
	}
	return typ, buf, true
}

func TestRegistryWritesAsSystem(t *testing.T) {
	needSystem(t)
	be := backend(t)
	base := testKey(t)
	path := strings.Split(base, `\`)
	t.Cleanup(func() {
		_ = registry.DeleteKey(registry.LOCAL_MACHINE, base+`\Sub\Deep`)
		_ = registry.DeleteKey(registry.LOCAL_MACHINE, base+`\Sub`)
		_ = registry.DeleteKey(registry.LOCAL_MACHINE, base)
	})
	child := func(n ...string) []string { return append(slices.Clone(path), n...) }
	set := func(p []string, name string, typ uint32, data []byte, exp *agentproto.RegExpect) agentproto.RegItem {
		return agentproto.RegItem{Action: agentproto.ActSetValue, Path: p, Name: &name, Type: typ, Data: b64(data), Expect: exp}
	}

	// Create: the scratch key is two levels under the hive's root, so only
	// its deletion is protected.
	if o := wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: path}).Outcomes[0]; !o.OK {
		t.Fatalf("create: %+v", o)
	}
	if o := wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: path}).Outcomes[0]; o.Code != agentproto.OutExists {
		t.Errorf("create twice: %+v", o)
	}
	if o := wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: child("Sub")}).Outcomes[0]; !o.OK {
		t.Fatalf("create sub: %+v", o)
	}

	// Every type the editor writes, read back with the registry API.
	cases := []struct {
		name string
		typ  uint32
		data []byte
	}{
		{"Text", registryrules.TypeSZ, u16bytes("hello", 0)},
		{"Expand", registryrules.TypeExpandSZ, u16bytes(`%SystemRoot%\system32`, 0)},
		{"Number", registryrules.TypeDWord, []byte{7, 0, 0, 0}},
		{"Big", registryrules.TypeQWord, []byte{1, 2, 3, 4, 5, 6, 7, 8}},
		{"Bin", registryrules.TypeBinary, []byte{0, 1, 2, 255}},
		{"List", registryrules.TypeMultiSZ, u16bytes("one", 0, 't', 'w', 'o', 0, 0)},
		{"", registryrules.TypeSZ, u16bytes("the default", 0)},
		{"Unicode é中", registryrules.TypeSZ, u16bytes("\U0001F600", 0)},
	}
	for _, c := range cases {
		res := wchange(t, be, "64", false, set(path, c.name, c.typ, c.data, nil))
		if o := res.Outcomes[0]; !o.OK || o.After == nil || o.After.Data != b64(c.data) {
			t.Errorf("%q: %+v", c.name, o)
		}
		if typ, got, ok := rawOf(t, base, c.name); !ok || typ != c.typ || !bytes.Equal(got, c.data) {
			t.Errorf("%q read back: %d %x %v", c.name, typ, got, ok)
		}
	}

	// A change that changes the type, checked against what was read.
	exp := &agentproto.RegExpect{Type: registryrules.TypeDWord, SHA256: agentproto.DataSHA256([]byte{7, 0, 0, 0})}
	res := wchange(t, be, "64", false, set(path, "Number", registryrules.TypeSZ, u16bytes("seven", 0), exp))
	if !res.Outcomes[0].OK || res.Backups[0].Type != registryrules.TypeDWord || res.Backups[0].Data != b64([]byte{7, 0, 0, 0}) {
		t.Fatalf("type change: %+v %+v", res.Outcomes[0], res.Backups[0])
	}
	if o := wchange(t, be, "64", false, set(path, "Number", registryrules.TypeSZ, u16bytes("eight", 0), exp)).Outcomes[0]; o.Code != agentproto.OutChangedSince {
		t.Errorf("stale: %+v", o)
	}
	if _, got, _ := rawOf(t, base, "Number"); !bytes.Equal(got, u16bytes("seven", 0)) {
		t.Errorf("a stale change wrote %x", got)
	}

	// Delete a value, and undo it from its backup.
	name := "Text"
	res = wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: path, Name: &name})
	if !res.Outcomes[0].OK {
		t.Fatalf("delete value: %+v", res.Outcomes[0])
	}
	if _, _, ok := rawOf(t, base, "Text"); ok {
		t.Error("the value is still there")
	}
	data, _ := base64.StdEncoding.DecodeString(res.Backups[0].Data)
	if o := wchange(t, be, "64", false, set(path, "Text", res.Backups[0].Type, data, &agentproto.RegExpect{Absent: true})).Outcomes[0]; !o.OK {
		t.Fatalf("undo: %+v", o)
	}
	if typ, got, _ := rawOf(t, base, "Text"); typ != registryrules.TypeSZ || !bytes.Equal(got, u16bytes("hello", 0)) {
		t.Errorf("undone: %d %x", typ, got)
	}

	// Delete a key with a subtree, restore it, and see its permissions come back.
	if o := wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: child("Sub", "Deep")}).Outcomes[0]; !o.OK {
		t.Fatalf("create deep: %+v", o)
	}
	wchange(t, be, "64", false, set(child("Sub", "Deep"), "d", registryrules.TypeDWord, []byte{9, 0, 0, 0}, nil))
	wchange(t, be, "64", false, set(child("Sub"), "s", registryrules.TypeSZ, u16bytes("sub", 0), nil))
	res = wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: child("Sub")})
	if o := res.Outcomes[0]; !o.OK || o.After.Existed {
		t.Fatalf("delete subtree: %+v", o)
	}
	if k, err := registry.OpenKey(registry.LOCAL_MACHINE, base+`\Sub`, registry.QUERY_VALUE); err == nil {
		k.Close()
		t.Fatal("the subtree is still there")
	}
	tree := res.Backups[0].Tree
	if len(tree) != 2 || tree[0].Sddl == "" {
		t.Fatalf("backup tree: %+v", tree)
	}
	res = wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActRestoreKey, Path: child("Sub"), Tree: tree})
	if o := res.Outcomes[0]; !o.OK || o.Message != "" {
		t.Fatalf("restore: %+v", o)
	}
	if typ, got, ok := rawOf(t, base+`\Sub\Deep`, "d"); !ok || typ != registryrules.TypeDWord || got[0] != 9 {
		t.Errorf("restored value: %d %x %v", typ, got, ok)
	}
	again := wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: child("Sub")})
	if !again.Outcomes[0].OK || again.Backups[0].Tree[0].Sddl != tree[0].Sddl || again.Backups[0].Tree[1].Sddl != tree[1].Sddl {
		t.Errorf("permissions after a restore differ: %q vs %q", again.Backups[0].Tree[0].Sddl, tree[0].Sddl)
	}

	// Refused and protected paths, in both views.
	for _, view := range []string{"64", "32"} {
		for _, p := range [][]string{{"SAM", "SAM"}, {"SOFTWARE", "EasyRMM", "x"}, {"SYSTEM", "CurrentControlSet", "Services", "EasyRMMAgent"}} {
			if o := wchange(t, be, view, true, set(p, "x", 4, []byte{1, 0, 0, 0}, nil)).Outcomes[0]; o.Code != agentproto.OutRefused {
				t.Errorf("%v in view %s: %+v", p, view, o)
			}
		}
	}
	prot := []string{"SOFTWARE", "Microsoft", "Windows", "CurrentVersion", "Run"}
	if o := wchange(t, be, "64", false, set(prot, "EasyRMMTestShouldNotExist", registryrules.TypeSZ, u16bytes("x", 0), nil)).Outcomes[0]; o.Code != agentproto.OutProtected {
		t.Errorf("Run key: %+v", o)
	}
	if _, _, ok := rawOf(t, strings.Join(prot, `\`), "EasyRMMTestShouldNotExist"); ok {
		t.Error("a protected key was written without the flag")
	}
	// The scratch key's own deletion is protected (two levels under the root).
	if o := wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: path}).Outcomes[0]; o.Code != agentproto.OutProtected {
		t.Errorf("delete at level 2: %+v", o)
	}

	// The 32-bit view writes under WOW6432Node.
	// The key exists in the 64-bit view only: the 32-bit view has no such key yet.
	if o := wchange(t, be, "32", false, set(path, "OnlyIn32", registryrules.TypeSZ, u16bytes("x86", 0), nil)).Outcomes[0]; o.Code != agentproto.OutNotFound {
		t.Errorf("32-bit write to a key the view does not have: %+v", o)
	}
	if o := wchange(t, be, "32", false, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: path}).Outcomes[0]; !o.OK {
		t.Fatalf("create in the 32-bit view: %+v", o)
	}
	t.Cleanup(func() { _ = registry.DeleteKey(registry.LOCAL_MACHINE, `SOFTWARE\WOW6432Node\`+path[1]) })
	if o := wchange(t, be, "32", false, set(path, "In32", registryrules.TypeDWord, []byte{3, 0, 0, 0}, nil)).Outcomes[0]; !o.OK || !strings.Contains(strings.ToUpper(o.Kernel), "WOW6432NODE") {
		t.Fatalf("32-bit set: %+v", o)
	}
	if _, _, ok := rawOf(t, `SOFTWARE\WOW6432Node\`+path[1], "In32"); !ok {
		t.Error("the 32-bit value is not under WOW6432Node")
	}
	if _, _, ok := rawOf(t, base, "In32"); ok {
		t.Error("the 32-bit value landed in the 64-bit view")
	}

	// A prepare reports the key and its subtree.
	pr := read(t, be, agentproto.RegistryInput{Op: "prepare", Path: path})
	if pr.Prep == nil || !pr.Prep.Exists || pr.Prep.Values < 7 {
		t.Errorf("prepare: %+v", pr.Prep)
	}

	// Finally the scratch key goes, with the flag its level needs.
	res = wchange(t, be, "64", true, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: path})
	if o := res.Outcomes[0]; !o.OK {
		t.Fatalf("delete scratch key: %+v", o)
	}
	if k, err := registry.OpenKey(registry.LOCAL_MACHINE, base, registry.QUERY_VALUE); err == nil {
		k.Close()
		t.Error("the scratch key is still there")
	}
}
