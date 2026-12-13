package create

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/checkpoints"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/storage"
)

const opID = "0b1a52e8-2f4c-4a93-8d6e-5d0c8ac4b0a1"

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(append(append(append(core.Actions(), storage.Actions()...), network.Actions()...), checkpoints.Actions()...), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func action(t *testing.T) winmod.Action {
	t.Helper()
	a, ok := catalog(t).Lookup("hyperv.vm_create")
	if !ok {
		t.Fatal("no hyperv.vm_create")
	}
	return a
}

// ADR-0099 section 4 and the WP-C brief: tier, permission, timeout, wait, drops, operation kind, reserve and the VM guards of vm_create.
func TestCatalogueTable(t *testing.T) {
	acts := Actions()
	if len(acts) != 1 {
		t.Fatalf("%d actions, want 1", len(acts))
	}
	a := acts[0]
	if a.Name != "hyperv.vm_create" || a.Permission != rbac.PermHyperVManage || a.Timeout != 600 || a.Wait != 5*time.Minute {
		t.Errorf("%+v", a)
	}
	if a.NeedsConfirm() || a.NeedsStepUp() || !a.Changes || a.Quick || a.IsNative() {
		t.Errorf("tier 1 expected: confirm %v step-up %v changes %v", a.NeedsConfirm(), a.NeedsStepUp(), a.Changes)
	}
	if a.Operation != "create" || a.NoHold || a.Registered || a.Control != "" || a.EndsVM || a.Guard != nil {
		t.Errorf("operation %q nohold %v registered %v control %q ends %v guard %v", a.Operation, a.NoHold, a.Registered, a.Control, a.EndsVM, a.Guard != nil)
	}
	if a.Reserve == nil || a.Check == nil {
		t.Error("vm_create has a reserve and a check")
	}
	if got := strings.Join(a.Invalidates, ","); got != "hyperv.vm_list,hyperv.vm_get,hyperv.tasks,hyperv.vhd_list,hyperv.switch_list" {
		t.Errorf("drops %s", got)
	}
	if got := strings.Join(a.AuditFromResult, ","); got != "opId,state" {
		t.Errorf("audit fields %s", got)
	}
	required := map[string]bool{}
	for _, p := range a.Params {
		if p.Required {
			required[p.Name] = true
		}
		if strings.HasPrefix(p.Name, "_") || p.Secret {
			t.Errorf("parameter %s", p.Name)
		}
	}
	for _, n := range []string{"opId", "name", "generation", "cpuCount", "memoryStartupMB", "diskMode"} {
		if !required[n] {
			t.Errorf("%s is not required", n)
		}
	}
	if len(required) != 6 {
		t.Errorf("required %v", required)
	}
}

func TestPinsMatchScripts(t *testing.T) {
	entries, err := scriptFS.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != len(Actions()) || len(pins) != len(entries) {
		t.Errorf("%d scripts, %d actions, %d pins", len(entries), len(Actions()), len(pins))
	}
	for _, a := range Actions() {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", a.Name)
		}
		for _, bad := range []string{"$env:", "-ComputerName", "-CimSession", "-AsJob", "Start-Job", "Invoke-Expression"} {
			if strings.Contains(a.Script, bad) {
				t.Errorf("%s contains %s", a.Name, bad)
			}
		}
		// The runner and the steps are embedded, pinned by their SHA-256, and the body goes through the shared start.
		for _, want := range []string{"$HvRunText", "$HvRunSha", "$HvStepsText", "$HvStepsSha", "$HvStepsPrefix = 'create'", "Start-HvOperation 'create' 'vm_create'"} {
			if !strings.Contains(a.Script, want) {
				t.Errorf("%s lacks %s", a.Name, want)
			}
		}
	}
}

// The steps file carries a function for every step the body names, in the names the runner calls (contract section 6.6).
func TestStepsFileNamesEveryStep(t *testing.T) {
	b, err := scriptFS.ReadFile("scripts/vm_create.ps1")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), "$HvStepsSha = '") || strings.Contains(string(b), "$HvStepsSha = ''") {
		t.Fatal("the script carries no steps file")
	}
	steps := readSrc(t, "steps.psm1")
	if err != nil {
		t.Fatal(err)
	}
	for _, step := range []string{"disk", "promote", "vm", "clear_marker", "start"} {
		for _, fn := range []string{"Invoke-Step-create-", "Test-Step-create-"} {
			if !strings.Contains(steps, "function "+fn+step+"(") {
				t.Errorf("no function %s%s", fn, step)
			}
		}
	}
	for _, fn := range []string{"Undo-delete_staged_disk", "Undo-delete_final_disk", "Undo-remove_vm", "Get-Safe-create"} {
		if !strings.Contains(steps, "function "+fn+"(") {
			t.Errorf("no function %s", fn)
		}
	}
	// Each rollback the body's step list names exists, and every writing step says it writes.
	lib := readSrc(t, "lib.txt")
	for _, name := range []string{"delete_staged_disk", "delete_final_disk", "remove_vm"} {
		if !strings.Contains(lib, "rollback = '"+name+"'") {
			t.Errorf("no step names the rollback %s", name)
		}
	}
	if !strings.Contains(lib, "name = 'disk'; title = 'Write the disk'; writing = $true; onFail = 'end'") {
		t.Error("the disk step is a writing step that ends the operation when it fails")
	}
}

// req is a valid request (a generation 2 machine, no disk) with the members of extra (JSON members, no braces) put over it.
func req(extra string) string {
	m := map[string]json.RawMessage{}
	base := `{"opId":"` + opID + `","name":"web-01","generation":2,"cpuCount":2,"memoryStartupMB":2048,"diskMode":"none"}`
	if err := json.Unmarshal([]byte(base), &m); err != nil {
		panic(err)
	}
	if extra != "" {
		var over map[string]json.RawMessage
		if err := json.Unmarshal([]byte("{"+extra+"}"), &over); err != nil {
			panic(err)
		}
		for k, v := range over {
			m[k] = v
		}
	}
	b, _ := json.Marshal(m)
	return string(b)
}

func accept(t *testing.T, extra string) {
	t.Helper()
	if _, err := action(t).Validate(json.RawMessage(req(extra))); err != nil {
		t.Errorf("%s was refused: %v", extra, err)
	}
}

func refuse(t *testing.T, extra string) *apperr.Error {
	t.Helper()
	_, err := action(t).Validate(json.RawMessage(req(extra)))
	if err == nil {
		t.Errorf("%s was accepted", extra)
		return nil
	}
	e, ok := apperr.As(err)
	if !ok {
		t.Errorf("%s: %v", extra, err)
	}
	return e
}

// The bounds of every parameter: the last value in range is taken, the first one out of range is refused.
func TestBounds(t *testing.T) {
	type row struct{ ok, bad []string }
	rows := map[string]row{
		"cpuCount":        {[]string{`"cpuCount":1`, `"cpuCount":240`}, []string{`"cpuCount":0`, `"cpuCount":241`, `"cpuCount":"2"`}},
		"generation":      {[]string{`"generation":1`}, []string{`"generation":0`, `"generation":3`}},
		"memoryStartupMB": {[]string{`"memoryStartupMB":32`, `"memoryStartupMB":4096`}, []string{`"memoryStartupMB":31`, `"memoryStartupMB":33`, `"memoryStartupMB":12582913`}},
		"disk size": {
			[]string{`"diskMode":"new","diskType":"dynamic","diskSizeGB":1`, `"diskMode":"new","diskType":"fixed","diskSizeGB":65536`},
			[]string{`"diskMode":"new","diskType":"dynamic","diskSizeGB":0`, `"diskMode":"new","diskType":"dynamic","diskSizeGB":65537`, `"diskMode":"new","diskType":"dynamic"`, `"diskMode":"new","diskSizeGB":10`},
		},
		"vlanId":         {[]string{`"vlanId":0`, `"vlanId":4094`}, []string{`"vlanId":-1`, `"vlanId":4095`}},
		"autoStartDelay": {[]string{`"autoStartDelay":3600`}, []string{`"autoStartDelay":3601`}},
		"switchId":       {[]string{`"switchId":"e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"`}, []string{`"switchId":"external"`, `"switchId":"*"`}},
		"enums":          {[]string{`"autoStopAction":"shut_down"`, `"checkpointType":"production_only"`, `"autoStartAction":"start_if_running"`}, []string{`"autoStopAction":"ShutDown"`, `"checkpointType":"none"`, `"diskMode":"remote"`}},
		"secure boot":    {[]string{`"secureBoot":true,"secureBootTemplate":"OpenSourceShieldedVM"`, `"tpm":true`}, []string{`"secureBootTemplate":"Custom"`}},
		"iso":            {[]string{`"isoPath":"D:\\ISO\\win.iso"`}, []string{`"isoPath":"D:\\ISO\\win.vhdx"`, `"isoPath":"win.iso"`, `"isoPath":"D:\\ISO\\*.iso"`}},
		"name":           {[]string{`"name":"a"`, `"name":"Web 01 (prod)"`}, []string{`"name":""`, `"name":" web"`, `"name":"a*b"`, `"name":"a\\b"`, `"name":"a:b"`}},
		"path":           {[]string{`"path":"D:\\VMs"`}, []string{`"path":"VMs"`, `"path":"D:\\VMs\\..\\x"`, `"path":"D:\\VMs/x"`, `"path":"\\\\srv\\share"`}},
		"unknown":        {nil, []string{`"deleteFiles":true`, `"_hold":{}`, `"vmId":"e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"`}},
	}
	for name, r := range rows {
		for _, v := range r.ok {
			t.Run(name+"/ok/"+v, func(t *testing.T) { accept(t, v) })
		}
		for _, v := range r.bad {
			t.Run(name+"/bad/"+v, func(t *testing.T) { _ = refuse(t, v) })
		}
	}
}

func readSrc(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile("src/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestMissingRequired(t *testing.T) {
	full := req("")
	for _, key := range []string{"opId", "name", "generation", "cpuCount", "memoryStartupMB", "diskMode"} {
		var m map[string]json.RawMessage
		if err := json.Unmarshal([]byte(full), &m); err != nil {
			t.Fatal(err)
		}
		delete(m, key)
		b, _ := json.Marshal(m)
		if _, err := action(t).Validate(b); err == nil {
			t.Errorf("a request without %s was accepted", key)
		}
	}
	// The server-only parameters are not the caller's (contract section 4).
	for _, p := range []string{`"_reserved":{"c":1}`, `"_hold":{}`, `"_registeredVmIds":"abcd1234"`} {
		_, err := action(t).Validate(json.RawMessage(req(p)))
		if e, ok := apperr.As(err); !ok || e.Code != winmod.ReservedParameterCode {
			t.Errorf("%s: %v", p, err)
		}
	}
}

func TestMemoryRules(t *testing.T) {
	accept(t, `"memoryDynamic":true,"memoryMinMB":512,"memoryMaxMB":8192`)
	accept(t, `"memoryDynamic":true,"memoryMinMB":2048,"memoryMaxMB":2048`)
	accept(t, `"memoryDynamic":false`)
	for _, bad := range []string{
		`"memoryDynamic":true`,
		`"memoryDynamic":true,"memoryMinMB":512`,
		`"memoryDynamic":true,"memoryMaxMB":8192`,
		`"memoryDynamic":true,"memoryMinMB":4096,"memoryMaxMB":8192`,
		`"memoryDynamic":true,"memoryMinMB":512,"memoryMaxMB":1024`,
		`"memoryDynamic":true,"memoryMinMB":511,"memoryMaxMB":8192`,
		`"memoryDynamic":true,"memoryMinMB":512,"memoryMaxMB":8191`,
	} {
		e := refuse(t, bad)
		if e != nil && e.Kind != apperr.KindInvalid {
			t.Errorf("%s: %v", bad, e)
		}
	}
}

// Each disk mode asks for what it needs, and only that.
func TestDiskModes(t *testing.T) {
	with := func(extra string) string {
		return req(extra)
	}
	ok := []string{
		`"diskMode":"none"`,
		`"diskMode":"new","diskType":"dynamic","diskSizeGB":80`,
		`"diskMode":"new","diskType":"fixed","diskSizeGB":4,"diskPath":"D:\\VMs\\web-01\\web-01.vhdx"`,
		`"diskMode":"existing","diskPath":"D:\\Disks\\golden.vhdx"`,
		`"diskMode":"differencing","parentPath":"D:\\Templates\\win.vhdx"`,
		`"diskMode":"differencing","parentPath":"D:\\Templates\\win.vhdx","diskPath":"D:\\VMs\\web-01\\web-01.vhdx"`,
		`"diskMode":"copy","sourcePath":"D:\\Templates\\win.vhdx"`,
	}
	for _, m := range ok {
		if _, err := action(t).Validate(json.RawMessage(with(m))); err != nil {
			t.Errorf("%s: %v", m, err)
		}
	}
	bad := []string{
		`"diskMode":"new","diskType":"dynamic"`,
		`"diskMode":"new","diskSizeGB":10`,
		`"diskMode":"existing"`,
		`"diskMode":"existing","diskPath":"D:\\Disks\\golden.txt"`,
		`"diskMode":"differencing"`,
		`"diskMode":"copy"`,
		`"diskMode":"copy","sourcePath":"D:\\Templates\\win.iso"`,
		`"diskMode":"new","diskType":"dynamic","diskSizeGB":4,"diskPath":"D:\\VMs\\..\\b.vhdx"`,
	}
	for _, m := range bad {
		if _, err := action(t).Validate(json.RawMessage(with(m))); err == nil {
			t.Errorf("%s was accepted", m)
		}
	}
}

// Generation 1 has no Secure Boot and no TPM, and generation 2 boots from a .vhdx only: not_supported, before a job exists.
func TestGenerationRules(t *testing.T) {
	notSupported := func(body string) {
		t.Helper()
		_, err := action(t).Validate(json.RawMessage(body))
		e, ok := apperr.As(err)
		if !ok || e.Code != "not_supported" || e.Kind != apperr.KindConflict {
			t.Errorf("%s: %v", body, err)
		}
	}
	gen1 := strings.Replace(req(""), `"generation":2`, `"generation":1`, 1)
	notSupported(strings.Replace(gen1, "}", `,"secureBoot":true}`, 1))
	notSupported(strings.Replace(gen1, "}", `,"tpm":true}`, 1))
	if _, err := action(t).Validate(json.RawMessage(strings.Replace(gen1, "}", `,"secureBoot":false,"tpm":false}`, 1))); err != nil {
		t.Errorf("generation 1 with both off: %v", err)
	}
	if _, err := action(t).Validate(json.RawMessage(gen1)); err != nil {
		t.Errorf("generation 1: %v", err)
	}
	vhd := strings.Replace(req(""), `"diskMode":"none"`, `"diskMode":"existing","diskPath":"D:\\Disks\\old.vhd"`, 1)
	notSupported(vhd)
	if _, err := action(t).Validate(json.RawMessage(strings.Replace(vhd, `"generation":2`, `"generation":1`, 1))); err != nil {
		t.Errorf("a .vhd on generation 1: %v", err)
	}
}

func TestCheckAndReserveDirect(t *testing.T) {
	p := func(kv ...any) map[string]any {
		m := map[string]any{"generation": int64(2), "memoryStartupMB": int64(2048)}
		for i := 0; i < len(kv); i += 2 {
			m[kv[i].(string)] = kv[i+1]
		}
		return m
	}
	if err := check(p()); err != nil {
		t.Error(err)
	}
	if err := check(p("diskMode", "new", "diskSizeGB", int64(5))); err == nil {
		t.Error("a new disk with no type")
	}
	if got := ext(`D:\a.b\disk`); got != "" {
		t.Errorf("ext of a folder-dotted name = %q", got)
	}
	if got := ext(`D:\x\Disk.VHDX`); got != ".vhdx" {
		t.Errorf("ext = %q", got)
	}
	if got := text(map[string]any{"a": 3}, "a"); got != "" {
		t.Errorf("text of a number = %q", got)
	}
	if got := num(map[string]any{"a": "x"}, "a"); got != 0 {
		t.Errorf("num of text = %d", got)
	}
	if got := on(map[string]any{"a": "x"}, "a"); got {
		t.Error("on of text")
	}
}

// Only a fixed new disk is reserved: its whole size on the drive of the disk, or of the VM's folder when the request names no disk path.
func TestReserve(t *testing.T) {
	const gb = int64(1) << 30
	cases := []struct {
		name  string
		p     map[string]any
		vol   string
		bytes int64
	}{
		{"fixed disk on its own drive", map[string]any{"diskMode": "new", "diskType": "fixed", "diskSizeGB": int64(40), "diskPath": `E:\Disks\a.vhdx`, "path": `D:\VMs`}, "e", 40 * gb},
		{"fixed disk in the VM folder's drive", map[string]any{"diskMode": "new", "diskType": "fixed", "diskSizeGB": int64(8), "path": `D:\VMs`}, "d", 8 * gb},
		{"an upper-case drive letter", map[string]any{"diskMode": "new", "diskType": "fixed", "diskSizeGB": int64(1), "path": `F:\VMs`}, "f", gb},
		{"dynamic disk", map[string]any{"diskMode": "new", "diskType": "dynamic", "diskSizeGB": int64(40), "path": `D:\VMs`}, "", 0},
		{"copy: the size is not known to the server", map[string]any{"diskMode": "copy", "sourcePath": `D:\T\a.vhdx`, "path": `D:\VMs`}, "", 0},
		{"existing", map[string]any{"diskMode": "existing", "diskPath": `D:\T\a.vhdx`}, "", 0},
		{"fixed disk with no path at all", map[string]any{"diskMode": "new", "diskType": "fixed", "diskSizeGB": int64(8)}, "", 0},
	}
	for _, c := range cases {
		got := reserve(c.p)
		if c.vol == "" {
			if len(got) != 0 {
				t.Errorf("%s: %+v", c.name, got)
			}
			continue
		}
		if len(got) != 1 || got[0].VolumeID != c.vol || got[0].Bytes != c.bytes {
			t.Errorf("%s: %+v", c.name, got)
		}
	}
}

// Every refusal code the body can print is in the console's table (TestEveryRefusalHasAText in the parent package checks the same for
// all of them); the ones that belong to this package are here.
func TestScriptRefusals(t *testing.T) {
	b, err := scriptFS.ReadFile("scripts/vm_create.ps1")
	if err != nil {
		t.Fatal(err)
	}
	for _, code := range []string{"exists", "vhd_busy", "switch_missing", "iso_missing", "parent_missing", "insufficient_memory", "not_supported", "not_found", "path_refused", "insufficient_space"} {
		if !strings.Contains(string(b), "Stop-With '"+code+"'") {
			t.Errorf("the script never refuses with %s", code)
		}
	}
}
