//go:build windows

package registry

import (
	"bytes"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows/registry"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// The rest of ADR-0067 on a real Windows, as LocalSystem: an import that
// fails puts back what it made (keys, values, a masked value), a masked value's
// data is in its backup, a reveal, REG_NONE, a preview, and the owner reader and
// hardening warnings of a prepare through a real PowerShell. Everything is
// under a random key below HKLM\SOFTWARE that is removed when the test ends.

func wrun(t *testing.T, be Backend, in agentproto.RegistryInput, o Options) *agentproto.RegistryResult {
	t.Helper()
	in.V, in.Rules = agentproto.RegistryWriteVersion, registryrules.Version
	if in.Hive == "" {
		in.Hive = "HKLM"
	}
	if in.View == "" {
		in.View = "64"
	}
	if in.Path == nil {
		in.Path = []string{}
	}
	if err := in.Check(); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	o.AgentVersion = "test"
	if err := Run(in, be, &out, o); err != nil {
		t.Fatal(err)
	}
	res, err := agentproto.ParseRegistryLines(agentproto.SplitResultLines(out.Bytes()))
	if err != nil || res.End == nil {
		t.Fatalf("%v\n%s", err, out.String())
	}
	return res
}

func scratch(t *testing.T) (string, []string) {
	t.Helper()
	base := testKey(t)
	path := strings.Split(base, `\`)
	t.Cleanup(func() {
		for _, sub := range []string{`\A\B`, `\A`, `\K`, `\Fresh`, ""} {
			_ = registry.DeleteKey(registry.LOCAL_MACHINE, base+sub)
		}
	})
	return base, path
}

func TestFailedImportPutsBackWhatItMadeAsSystem(t *testing.T) {
	needSystem(t)
	be := backend(t)
	base, path := scratch(t)
	setRaw2 := func(sub, name string, typ uint32, data []byte) {
		k, _, err := registry.CreateKey(registry.LOCAL_MACHINE, base+sub, registry.SET_VALUE|registry.CREATE_SUB_KEY)
		if err != nil {
			t.Fatal(err)
		}
		k.Close()
		setRaw(t, base+sub, name, typ, data)
	}
	setRaw2("", "Level", registryrules.TypeDWord, []byte{1, 0, 0, 0})
	setRaw2("", "ApiToken", registryrules.TypeSZ, u16bytes("s3cret", 0))
	setRaw2("", "Gone", registryrules.TypeSZ, u16bytes("keep me", 0))
	setRaw2("", "None", registryrules.TypeNone, []byte{9, 8, 7})

	n := func(s string) *string { return &s }
	item := func(p []string, name string, typ uint32, data []byte) agentproto.RegItem {
		return agentproto.RegItem{Action: agentproto.ActSetValue, Path: p, Name: n(name), Type: typ, Data: b64(data)}
	}
	items := []agentproto.RegItem{
		{Action: agentproto.ActCreateKey, Path: append(slices.Clone(path), "A"), Ensure: true},
		item(path, "Level", registryrules.TypeDWord, []byte{9, 0, 0, 0}),
		item(append(slices.Clone(path), "A"), "New", registryrules.TypeDWord, []byte{2, 0, 0, 0}),
		{Action: agentproto.ActDeleteValue, Path: path, Name: n("Gone"), Ensure: true},
		item(path, "ApiToken", registryrules.TypeSZ, u16bytes("new", 0)),
		// REG_NONE over a REG_NONE value: written and put back.
		item(path, "None", registryrules.TypeNone, []byte{1}),
		// Windows does not allow a key under a hive's own root: the import stops here.
		{Action: agentproto.ActCreateKey, Path: []string{"EasyRMMTestRootLevel"}},
		item(path, "never", registryrules.TypeDWord, []byte{3, 0, 0, 0}),
	}
	res := wrun(t, be, agentproto.RegistryInput{Op: "change", Items: items, StopOnError: true}, Options{})
	if o := res.Outcomes[6]; o.OK {
		_ = registry.DeleteKey(registry.LOCAL_MACHINE, "EasyRMMTestRootLevel")
		t.Fatalf("a key at a hive's root was made: %+v", o)
	}
	if o := res.Outcomes[7]; o.Code != agentproto.OutSkipped {
		t.Errorf("after the failure: %+v", o)
	}
	var rolled []int
	for _, r := range res.Rollbacks {
		if !r.OK {
			t.Errorf("a rollback failed: %+v", r)
		}
		rolled = append(rolled, r.I)
	}
	if !slices.Equal(rolled, []int{5, 4, 3, 2, 1, 0}) {
		t.Fatalf("rolled back %v", rolled)
	}
	// Everything is as it was, read with the registry API.
	for name, want := range map[string]struct {
		typ  uint32
		data []byte
	}{
		"Level":    {registryrules.TypeDWord, []byte{1, 0, 0, 0}},
		"ApiToken": {registryrules.TypeSZ, u16bytes("s3cret", 0)},
		"Gone":     {registryrules.TypeSZ, u16bytes("keep me", 0)},
		"None":     {registryrules.TypeNone, []byte{9, 8, 7}},
	} {
		if typ, got, ok := rawOf(t, base, name); !ok || typ != want.typ || !bytes.Equal(got, want.data) {
			t.Errorf("%s after the rollback: %d %x %v", name, typ, got, ok)
		}
	}
	if _, err := registry.OpenKey(registry.LOCAL_MACHINE, base+`\A`, registry.QUERY_VALUE); err == nil {
		t.Error("the key the import made is still there")
	}
	if _, _, ok := rawOf(t, base, "never"); ok {
		t.Error("an item after the stop was made")
	}
	// The masked value's data was in its backup (for the server to keep apart), and not in any outcome.
	for _, b := range res.Backups {
		if b.Name != nil && *b.Name == "ApiToken" && (!b.Masked || b.Data != b64(u16bytes("s3cret", 0))) {
			t.Errorf("the masked backup: %+v", b)
		}
	}
	for _, o := range res.Outcomes {
		if o.After != nil && o.After.Masked && o.After.Data != "" {
			t.Errorf("a masked value after a change: %+v", o)
		}
	}
}

func TestMaskedKeyDeleteAndRestoreFromTheBackupAsSystem(t *testing.T) {
	needSystem(t)
	be := backend(t)
	base, path := scratch(t)
	k, _, err := registry.CreateKey(registry.LOCAL_MACHINE, base+`\K`, registry.SET_VALUE|registry.CREATE_SUB_KEY)
	if err != nil {
		t.Fatal(err)
	}
	k.Close()
	setRaw(t, base+`\K`, "Password", registryrules.TypeSZ, u16bytes("pw", 0))
	setRaw(t, base+`\K`, "Plain", registryrules.TypeDWord, []byte{4, 0, 0, 0})
	del := agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: append(slices.Clone(path), "K")}
	res := wchange(t, be, "64", true, del)
	if !res.Outcomes[0].OK {
		t.Fatalf("%+v", res.Outcomes[0])
	}
	inv, err := agentproto.InverseItem(del, res.Backups[0], res.Outcomes[0].After, false)
	if err != nil {
		t.Fatal(err)
	}
	if res = wchange(t, be, "64", true, inv); !res.Outcomes[0].OK {
		t.Fatalf("%+v", res.Outcomes[0])
	}
	if typ, got, ok := rawOf(t, base+`\K`, "Password"); !ok || typ != registryrules.TypeSZ || !bytes.Equal(got, u16bytes("pw", 0)) {
		t.Errorf("the masked value after the restore: %d %x %v", typ, got, ok)
	}
	if typ, got, ok := rawOf(t, base+`\K`, "Plain"); !ok || typ != registryrules.TypeDWord || got[0] != 4 {
		t.Errorf("the plain value after the restore: %d %x %v", typ, got, ok)
	}
}

func TestRevealAndRegNoneAsSystem(t *testing.T) {
	needSystem(t)
	be := backend(t)
	base, path := scratch(t)
	k, _, err := registry.CreateKey(registry.LOCAL_MACHINE, base, registry.SET_VALUE|registry.CREATE_SUB_KEY)
	if err != nil {
		t.Fatal(err)
	}
	k.Close()
	setRaw(t, base, "ApiToken", registryrules.TypeSZ, u16bytes("hunter2", 0))
	setRaw(t, base, "Level", registryrules.TypeDWord, []byte{1, 0, 0, 0})
	n := func(s string) *string { return &s }
	res := wrun(t, be, agentproto.RegistryInput{Op: "reveal", Path: path, ValueName: n("ApiToken")}, Options{})
	if len(res.Values) != 1 || !res.Values[0].Masked || res.Values[0].Base64 != b64(u16bytes("hunter2", 0)) || res.Values[0].Text != nil {
		t.Fatalf("%+v %+v", res.Values, res.Errors)
	}
	res = wrun(t, be, agentproto.RegistryInput{Op: "reveal", Path: path, ValueName: n("Level")}, Options{})
	if len(res.Values) != 0 || len(res.Errors) != 1 {
		t.Errorf("a value that is not masked was revealed: %+v", res)
	}
	// A plain read of the masked value never shows it.
	r := read(t, be, agentproto.RegistryInput{Op: "value", Path: path, ValueName: n("ApiToken")})
	if len(r.Values) != 1 || !r.Values[0].Masked || r.Values[0].Base64 != "" || r.Values[0].Text != nil {
		t.Errorf("%+v", r.Values)
	}
	// REG_NONE is written, read back and backed up.
	cr := wchange(t, be, "64", false, agentproto.RegItem{Action: agentproto.ActSetValue, Path: path, Name: n("none"), Type: registryrules.TypeNone, Data: b64([]byte{1, 2, 3})})
	if o := cr.Outcomes[0]; !o.OK {
		t.Fatalf("%+v", o)
	}
	if typ, got, ok := rawOf(t, base, "none"); !ok || typ != registryrules.TypeNone || !bytes.Equal(got, []byte{1, 2, 3}) {
		t.Errorf("REG_NONE: %d %x %v", typ, got, ok)
	}
}

func TestPreviewAndPrepareWarningsAsSystem(t *testing.T) {
	needSystem(t)
	be := backend(t)
	base, path := scratch(t)
	k, _, err := registry.CreateKey(registry.LOCAL_MACHINE, base, registry.SET_VALUE|registry.CREATE_SUB_KEY)
	if err != nil {
		t.Fatal(err)
	}
	k.Close()
	setRaw(t, base, "Level", registryrules.TypeDWord, []byte{1, 0, 0, 0})
	setRaw(t, base, "Same", registryrules.TypeDWord, []byte{2, 0, 0, 0})
	n := func(s string) *string { return &s }
	sha := agentproto.DataSHA256
	items := []agentproto.RegPreviewItem{
		{Action: agentproto.ActCreateKey, Path: path},
		{Action: agentproto.ActCreateKey, Path: append(slices.Clone(path), "Fresh")},
		{Action: agentproto.ActSetValue, Path: path, Name: n("Level"), Type: registryrules.TypeDWord, SHA256: sha([]byte{9, 0, 0, 0})},
		{Action: agentproto.ActSetValue, Path: path, Name: n("Same"), Type: registryrules.TypeDWord, SHA256: sha([]byte{2, 0, 0, 0})},
		{Action: agentproto.ActSetValue, Path: path, Name: n("New"), Type: registryrules.TypeDWord, SHA256: sha([]byte{3, 0, 0, 0})},
		{Action: agentproto.ActDeleteValue, Path: path, Name: n("Level")},
		{Action: agentproto.ActDeleteKey, Path: append(slices.Clone(path), "Nope")},
		{Action: agentproto.ActCreateKey, Path: []string{"SAM", "SAM", "X"}},
	}
	start := time.Now()
	res := wrun(t, be, agentproto.RegistryInput{Op: "preview", Preview: items}, defaultOptions("test"))
	t.Logf("a preview of %d items, with the real reader, took %s", len(items), time.Since(start))
	want := []string{"unchanged", "added", "changed", "unchanged", "added", "deleted", "unchanged", "refused"}
	for i, d := range res.Diffs {
		if d.State != want[i] {
			t.Errorf("item %d: %+v, want %s", i, d, want[i])
		}
		if d.Owner == "owner" && d.Policy == "" {
			t.Logf("item %d: an owner with no policy: %+v", i, d)
		}
	}
	if len(res.Diffs) != len(items) {
		t.Fatalf("%d lines", len(res.Diffs))
	}
	// A real prepare: the reader ran as a child of this process, and answered
	// (an owner, none, or cannot tell: never absent for an HKLM value).
	start = time.Now()
	p := wrun(t, be, agentproto.RegistryInput{Op: "prepare", Path: path, ValueName: n("Level")}, defaultOptions("test"))
	t.Logf("a prepare with the real reader took %s: %+v", time.Since(start), p.Prep.Owner)
	if p.Prep == nil || p.Prep.Owner == nil || p.Prep.Owner.Asked != 1 {
		t.Fatalf("%+v", p.Prep)
	}
	switch p.Prep.Owner.Result {
	case "owner", "none", "cannot_tell":
	default:
		t.Errorf("%+v", p.Prep.Owner)
	}
	// A value Group Policy would own is looked for where policies live: the reader answers for it too.
	pol := wrun(t, be, agentproto.RegistryInput{Op: "prepare", Path: []string{"SOFTWARE", "Policies", "Microsoft", "Windows", "WindowsUpdate", "AU"}, ValueName: n("NoAutoUpdate")}, defaultOptions("test"))
	if pol.Prep == nil || pol.Prep.Owner == nil {
		t.Errorf("a policy value has no owner answer: %+v", pol.Prep)
	} else {
		t.Logf("NoAutoUpdate under Policies: %+v", pol.Prep.Owner)
	}
	// The hardening manifest, read from where the hardening script keeps it: absent or present, never an error that stops a prepare.
	if raw, err := readHardeningManifest(); err != nil {
		t.Logf("no hardening manifest on this computer: %v", err)
	} else {
		t.Logf("a hardening manifest of %d bytes lists %q for the scratch value", len(raw), HardeningModule(raw, `HKLM\`+base, n("Level")))
	}
}
