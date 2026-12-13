package hvlib

import (
	"encoding/json"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

const body = "Set-StrictMode -Version Latest\n"

func scripts() Scripts {
	return Scripts{
		FS:   fstest.MapFS{"scripts/x.ps1": {Data: []byte(body)}},
		Pins: map[string]string{"x": agentproto.HashScript(body)},
	}
}

func TestConstructorsSetTheTier(t *testing.T) {
	s := scripts()
	for _, c := range []struct {
		name                          string
		a                             winmod.Action
		changes, confirm, destructive bool
		keep                          time.Duration
	}{
		{"read", Read(s, "x", "X", 60, rbac.PermHyperVView, VMID()), false, false, false, ReadKeep},
		{"tier 1", Change(s, "x", "X", 60, rbac.PermHyperVOperate, VMID()), true, false, false, ChangeKeep},
		{"tier 2", Tier2(s, "x", "X", 60, rbac.PermHyperVManage, "vmName", VMID(), VMName()), true, true, false, ChangeKeep},
		{"tier 3", Tier3(s, "x", "X", 60, rbac.PermHyperVDestroy, "vmName", VMID(), VMName()), true, false, true, ChangeKeep},
	} {
		a := c.a
		a.Decode = winmod.Typed[Changed]()
		if _, err := winmod.NewCatalog(a); err != nil {
			t.Errorf("%s: %v", c.name, err)
		}
		if a.Name != "hyperv.x" || a.Changes != c.changes || a.Confirm != c.confirm || a.Destructive != c.destructive || a.Keep != c.keep {
			t.Errorf("%s: %+v", c.name, a)
		}
		if a.NeedsStepUp() != c.destructive {
			t.Errorf("%s: step-up is %v", c.name, a.NeedsStepUp())
		}
	}
	d := DeviceSubject(Tier2(s, "x", "X", 60, rbac.PermHyperVManage, "device", Device()))
	if !d.SubjectIsDeviceName || d.Subject != "device" {
		t.Error("DeviceSubject did not bind the subject to the computer's name")
	}
}

func TestAMissingScriptPanics(t *testing.T) {
	defer func() {
		if recover() == nil {
			t.Error("a missing script must panic when the catalog is built")
		}
	}()
	Read(scripts(), "nope", "N", 60, rbac.PermHyperVView)
}

func TestNewNameRefusesWildcardsAndPathCharacters(t *testing.T) {
	for _, bad := range []string{"*", "a*", "a?", "a[1]", "a]", "a`b", `a\b`, "a/b", "a:b", `a"b`, "a<b", "a>b", "a|b", " a", "a ", "a\x00b", "a\nb", "\t"} {
		if CheckNewName(bad) == "" {
			t.Errorf("%q was accepted as a new name", bad)
		}
	}
	for _, ok := range []string{"web-01", "VM (test)", "Ärger 2", "a.b_c", "a'b", "a$b", "a&b"} {
		if msg := CheckNewName(ok); msg != "" {
			t.Errorf("%q refused: %s", ok, msg)
		}
	}
	a := Read(scripts(), "x", "X", 60, rbac.PermHyperVView, NewName("name"))
	a.Decode = winmod.Typed[Changed]()
	for _, bad := range []string{`{"name":"a*"}`, `{"name":"a\u0000"}`, `{"name":""}`, `{"name":"` + strings.Repeat("a", 101) + `"}`, `{"name":5}`} {
		if _, err := a.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	if _, err := a.Validate(json.RawMessage(`{"name":"web-01"}`)); err != nil {
		t.Error(err)
	}
}

func TestPathChecks(t *testing.T) {
	for _, bad := range []string{
		"", "C:", `\\srv\share\a`, "relative", `C:\a[1]\b`, `C:\a]`, "C:\\a`b", `C:\a*`, `C:\a?`, `C:\a|b`, `C:\a<b`, `C:\a"b`,
		"C:/a", `C:\a\..\b`, `C:\a\.\b`, `C:\PROGRA~1\x`, `C:\VMS~2`, `C:\a:b`, `C:\a\x.vhdx:stream`, "C:\\a\x00", "C:\\a\nb", `\\?\C:\a`, `1:\a`,
	} {
		if CheckPath(bad) == "" {
			t.Errorf("%q was accepted as a path", bad)
		}
	}
	for _, ok := range []string{`C:\`, `C:\HyperV\vm 1\disk.vhdx`, `d:\VMs`, `C:\ProgramData\Microsoft\Windows\Hyper-V`, `C:\ProgramData\Microsoft\Windows\Virtual Hard Disks\a.vhdx`, `C:\a~b`, `C:\a~`} {
		if msg := CheckPath(ok); msg != "" {
			t.Errorf("%q refused: %s", ok, msg)
		}
	}
}

func TestPagingParameters(t *testing.T) {
	a := Read(scripts(), "x", "X", 60, rbac.PermHyperVView, After(), PageSize(), Match())
	a.Decode = winmod.Typed[Changed]()
	for _, bad := range []string{`{"pageSize":0}`, `{"pageSize":101}`, `{"after":"x"}`, `{"after":"e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"}`, `{"after":"e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf|` + strings.Repeat("a", 200) + `"}`} {
		if _, err := a.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	for _, ok := range []string{`{}`, `{"pageSize":100,"match":"web"}`, `{"after":"e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf|hv guest (1)"}`} {
		if _, err := a.Validate(json.RawMessage(ok)); err != nil {
			t.Errorf("%s: %v", ok, err)
		}
	}
}

func TestVMIDIsAGUID(t *testing.T) {
	a := Read(scripts(), "x", "X", 60, rbac.PermHyperVView, VMID())
	a.Decode = winmod.Typed[Changed]()
	for _, bad := range []string{`{}`, `{"vmId":"hv-guest-1"}`, `{"vmId":"*"}`, `{"vmId":"e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3c"}`} {
		if _, err := a.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	c, err := a.Validate(json.RawMessage(`{"vmId":"{E6ED6ED9-1B15-4FAC-9E7A-B443EA5DC3CF}"}`))
	if err != nil || !strings.Contains(string(c.Params), "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf") {
		t.Errorf("the ID is not canonical: %v %s", err, c.Params)
	}
}

func lookup(inv *Inventory, age time.Duration) winmod.SnapshotLookup {
	return func(action string, maxAge time.Duration) (json.RawMessage, bool) {
		if inv == nil || action != "hyperv.inventory" || maxAge < age {
			return nil, false
		}
		b, _ := json.Marshal(inv)
		return b, true
	}
}

func TestGuardNotClustered(t *testing.T) {
	const id = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	inv := &Inventory{VMs: []InventoryVM{{ID: id, Name: "a", Clustered: true}, {ID: "b1ff204a-031a-4097-8b66-7d5b4533771d", Name: "b"}}}
	err := GuardNotClustered(lookup(inv, time.Minute), map[string]any{"vmId": strings.ToUpper(id)})
	var e *apperr.Error
	if !asError(err, &e) || e.Kind != apperr.KindConflict || e.Code != "clustered_vm" {
		t.Fatalf("a clustered VM: %v", err)
	}
	for name, c := range map[string]struct {
		look   winmod.SnapshotLookup
		params map[string]any
	}{
		"a VM that is not clustered": {lookup(inv, time.Minute), map[string]any{"vmId": "b1ff204a-031a-4097-8b66-7d5b4533771d"}},
		"no snapshot":                {lookup(nil, 0), map[string]any{"vmId": id}},
		"an old snapshot":            {lookup(inv, 3*InventoryMaxAge), map[string]any{"vmId": id}},
		"a VM the list lacks":        {lookup(inv, time.Minute), map[string]any{"vmId": "00000000-0000-4000-8000-000000000001"}},
		"no VM in the request":       {lookup(inv, time.Minute), map[string]any{}},
		"no lookup":                  {nil, map[string]any{"vmId": id}},
	} {
		if err := GuardNotClustered(c.look, c.params); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	bad := func(string, time.Duration) (json.RawMessage, bool) { return json.RawMessage(`{`), true }
	if err := GuardNotClustered(bad, map[string]any{"vmId": id}); err != nil {
		t.Errorf("an unreadable snapshot: %v", err)
	}
}

func TestReserveOn(t *testing.T) {
	for name, tc := range map[string]struct {
		path  string
		bytes int64
		want  []winmod.Reservation
	}{
		"upper-case letter is keyed lower case": {`D:\VMs\a.vhdx`, 1 << 30, []winmod.Reservation{{VolumeID: "d", Bytes: 1 << 30}}},
		"lower-case letter":                     {`c:\x`, 5, []winmod.Reservation{{VolumeID: "c", Bytes: 5}}},
		"no bytes writes nothing":               {`D:\x`, 0, nil},
		"negative bytes writes nothing":         {`D:\x`, -1, nil},
		"a path the check refuses":              {`\\server\share\a.vhdx`, 100, nil},
		"a relative path":                       {`a\b`, 100, nil},
		"a wildcard path":                       {`D:\a*.vhdx`, 100, nil},
		"a dot dot path":                        {`D:\a\..\b`, 100, nil},
		"an empty path":                         {``, 100, nil},
	} {
		t.Run(name, func(t *testing.T) {
			got := ReserveOn(tc.path, tc.bytes)
			if len(got) != len(tc.want) || (len(got) == 1 && got[0] != tc.want[0]) {
				t.Fatalf("ReserveOn(%q, %d) = %v, want %v", tc.path, tc.bytes, got, tc.want)
			}
		})
	}
}

func asError(err error, target **apperr.Error) bool {
	e, ok := apperr.As(err)
	*target = e
	return ok
}
