package storage

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
)

const (
	vmID  = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	opID  = "0b1f9c1e-5f6d-4d8f-8e0a-7c3d2b1a9f10"
	disk  = `D:\VMs\data.vhdx`
	other = `D:\VMs\copy.vhdx`
)

// The catalog needs the foundation's: the drops name its reads.
func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(core.Actions(), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// ADR-0099 section 4 and brief WP-ST: tier, permission, timeout, wait, subject, operation kind and what each drops.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		perm            rbac.Permission
		timeout         int
		wait            time.Duration
		confirm, stepUp bool
		subject         string
		operation       string
		drops           string
		endsVM          bool
	}
	const m = time.Minute
	dv := "hyperv.vhd_list,hyperv.vm_get,hyperv.tasks"
	dm := "hyperv.vhd_list,hyperv.vm_get,hyperv.vm_list,hyperv.tasks"
	want := map[string]row{
		"vhd_create":     {rbac.PermHyperVManage, 120, 5 * m, false, false, "", "write", dv, false},
		"vhd_copy":       {rbac.PermHyperVManage, 120, 5 * m, false, false, "", "write", dv, false},
		"vhd_convert":    {rbac.PermHyperVManage, 120, 5 * m, false, false, "", "write", dv, false},
		"vhd_compact":    {rbac.PermHyperVManage, 120, 5 * m, false, false, "", "job", dv, false},
		"vhd_expand":     {rbac.PermHyperVManage, 120, 5 * m, true, false, "path", "job", dv, false},
		"vhd_shrink":     {rbac.PermHyperVDestroy, 120, 2 * m, true, true, "path", "job", dv, false},
		"vhd_merge":      {rbac.PermHyperVDestroy, 120, 2 * m, true, true, "path", "job", dv, false},
		"vhd_delete":     {rbac.PermHyperVDestroy, 60, 2 * m, true, true, "path", "", dv, false},
		"vm_disk_attach": {rbac.PermHyperVManage, 120, 5 * m, true, false, "vmName", "", dm, false},
		"vm_disk_detach": {rbac.PermHyperVManage, 120, 5 * m, true, false, "vmName", "", dm, false},
		"vm_dvd_set":     {rbac.PermHyperVManage, 60, 5 * m, false, false, "", "", dm, false},
	}
	c := catalog(t)
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.Timeout != w.timeout || a.Wait != w.wait || a.NeedsConfirm() != w.confirm || a.NeedsStepUp() != w.stepUp ||
			a.Subject != w.subject || a.Operation != w.operation || strings.Join(a.Invalidates, ",") != w.drops || a.EndsVM != w.endsVM {
			t.Errorf("%s: %+v", name, a)
		}
		if !a.Changes || a.Guard == nil || strings.Join(a.AuditFromResult, ",") != "old,new" || a.Quick || a.IsNative() {
			t.Errorf("%s: changes=%v guard=%v audit=%v", name, a.Changes, a.Guard != nil, a.AuditFromResult)
		}
		if a.Operation != "" && a.NoHold {
			t.Errorf("%s: a writing operation holds restarts", name)
		}
		if a.Registered != (name == "vhd_delete") {
			t.Errorf("%s: Registered = %v", name, a.Registered)
		}
	}
	for _, name := range []string{"vhd_list", "vhd_get"} {
		a, ok := c.Lookup("hyperv." + name)
		if !ok || a.Permission != rbac.PermHyperVView || a.Changes || a.NeedsConfirm() || !a.IsPlainRead() {
			t.Errorf("%s is not a plain read: %+v", name, a)
		}
	}
	list, _ := c.Lookup("hyperv.vhd_list")
	get, _ := c.Lookup("hyperv.vhd_get")
	if list.Freshness != time.Minute || list.Timeout != 120 || get.Freshness != 0 || get.Timeout != 60 || list.Schedule != 0 {
		t.Errorf("reads: list %v/%d get %v/%d", list.Freshness, list.Timeout, get.Freshness, get.Timeout)
	}
	if len(Actions()) != len(want)+2 {
		t.Errorf("%d actions, want %d", len(Actions()), len(want)+2)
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
		if strings.Contains(a.Script, "$env:") || strings.Contains(a.Script, "-ComputerName") || strings.Contains(a.Script, "-CimSession") {
			t.Errorf("%s reads the environment or reaches another computer", a.Name)
		}
		for _, want := range []string{"    Import-HyperV\n"} {
			if !strings.Contains(a.Script, want) {
				t.Errorf("%s lacks %q", a.Name, want)
			}
		}
	}
}

func validate(t *testing.T, name, raw string) error {
	t.Helper()
	a, ok := catalog(t).Lookup("hyperv." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	_, err := a.Validate(json.RawMessage(raw))
	return err
}

func TestParameters(t *testing.T) {
	good := map[string]string{
		"vhd_list":       `{}`,
		"vhd_get":        `{"path":"` + strings.ReplaceAll(disk, `\`, `\\`) + `"}`,
		"vhd_create":     `{"opId":"` + opID + `","path":"D:\\VMs\\a.vhdx","type":"dynamic","sizeMiB":1024}`,
		"vhd_copy":       `{"opId":"` + opID + `","path":"D:\\VMs\\a.vhdx","target":"D:\\VMs\\b.vhdx","sizeMiB":64}`,
		"vhd_convert":    `{"opId":"` + opID + `","path":"D:\\VMs\\a.vhd","target":"D:\\VMs\\b.vhdx","type":"fixed","sizeMiB":64}`,
		"vhd_compact":    `{"opId":"` + opID + `","path":"D:\\VMs\\a.vhdx","mode":"prezeroed"}`,
		"vhd_expand":     `{"opId":"` + opID + `","path":"D:\\VMs\\a.vhdx","sizeMiB":2048}`,
		"vhd_shrink":     `{"opId":"` + opID + `","path":"D:\\VMs\\a.vhdx","sizeMiB":512}`,
		"vhd_merge":      `{"opId":"` + opID + `","path":"D:\\VMs\\a.avhdx"}`,
		"vhd_delete":     `{"path":"D:\\VMs\\a.vhdx"}`,
		"vm_disk_attach": `{"vmId":"` + vmID + `","vmName":"a","path":"D:\\VMs\\a.vhdx"}`,
		"vm_disk_detach": `{"vmId":"` + vmID + `","vmName":"a","controller":"scsi","number":0,"location":1}`,
		"vm_dvd_set":     `{"vmId":"` + vmID + `","vmName":"a","path":"D:\\iso\\a.iso"}`,
	}
	for name, raw := range good {
		if name == "vhd_merge" {
			// .avhdx passes the format check (the script refuses it with file_type); here only the shape is asserted
			raw = strings.ReplaceAll(raw, "a.avhdx", "a.vhdx")
		}
		if err := validate(t, name, raw); err != nil {
			t.Errorf("%s refused %s: %v", name, raw, err)
		}
	}
	bad := map[string][]string{
		"vhd_get":        {`{}`, `{"path":"relative.vhdx"}`, `{"path":"D:\\a\\*.vhdx"}`, `{"path":"D:\\a\\..\\b.vhdx"}`, `{"path":"D:\\VMPROG~1\\a.vhdx"}`},
		"vhd_list":       {`{"path":"\\\\server\\share"}`},
		"vhd_create":     {`{"path":"D:\\a.vhdx","type":"dynamic","sizeMiB":10}`, `{"opId":"` + opID + `","path":"D:\\a.vhdx","type":"fixed"}`, `{"opId":"` + opID + `","path":"D:\\a.vhdx","type":"huge","sizeMiB":10}`, `{"opId":"` + opID + `","path":"D:\\a.vhdx","type":"fixed","sizeMiB":2}`, `{"opId":"` + opID + `","path":"D:\\a.vhdx","type":"fixed","sizeMiB":67108865}`, `{"opId":"` + opID + `","path":"D:\\a.iso","type":"fixed","sizeMiB":10}`, `{"opId":"` + opID + `","path":"D:\\a.vhdx","type":"differencing"}`, `{"opId":"` + opID + `","path":"D:\\a.vhdx","type":"differencing","parentPath":"D:\\p.vhd"}`, `{"opId":"` + opID + `","path":"D:\\a.vhdx","type":"differencing","parentPath":"D:\\p.vhdx","sizeMiB":5}`, `{"opId":"` + opID + `","path":"D:\\a.vhdx","type":"fixed","sizeMiB":5,"parentPath":"D:\\p.vhdx"}`},
		"vhd_copy":       {`{"opId":"` + opID + `","path":"D:\\a.vhdx","target":"D:\\A.VHDX","sizeMiB":1}`, `{"opId":"` + opID + `","path":"D:\\a.vhdx","target":"D:\\b.iso","sizeMiB":1}`, `{"opId":"` + opID + `","path":"D:\\a.iso","target":"D:\\b.vhdx","sizeMiB":1}`, `{"path":"D:\\a.vhdx","target":"D:\\b.vhdx","sizeMiB":1}`},
		"vhd_convert":    {`{"opId":"` + opID + `","path":"D:\\a.vhdx","target":"D:\\b.vhdx","type":"differencing","sizeMiB":1}`},
		"vhd_compact":    {`{"opId":"` + opID + `","path":"D:\\a.vhdx","mode":"full"}`},
		"vm_disk_detach": {`{"vmId":"` + vmID + `","vmName":"a","controller":"sata","number":0,"location":1}`, `{"vmId":"` + vmID + `","vmName":"a","controller":"ide","number":4,"location":1}`, `{"vmId":"*","vmName":"a","controller":"ide","number":0,"location":1}`},
		"vm_disk_attach": {`{"vmId":"` + vmID + `","vmName":" a","path":"D:\\a.vhdx"}`},
	}
	for name, raws := range bad {
		for _, raw := range raws {
			if err := validate(t, name, raw); err == nil {
				t.Errorf("%s took %s", name, raw)
			}
		}
	}
}

// The typed confirmation is "hyperv.<action>:<subject>" with the framework's subject; a tier 3 needs a step-up and a tier 2 does not.
func TestConfirmations(t *testing.T) {
	c := catalog(t)
	a, _ := c.Lookup("hyperv.vhd_shrink")
	ck, err := a.Validate(json.RawMessage(`{"opId":"` + opID + `","path":"D:\\VMs\\a.vhdx","sizeMiB":512}`))
	if err != nil || ck.Subject != `D:\VMs\a.vhdx` || a.ConfirmText(ck.Subject) != `hyperv.vhd_shrink:D:\VMs\a.vhdx` {
		t.Errorf("shrink: %v %+v", err, ck)
	}
	at, _ := c.Lookup("hyperv.vm_disk_detach")
	ck, err = at.Validate(json.RawMessage(`{"vmId":"` + vmID + `","vmName":"hv-guest-1","controller":"scsi","number":0,"location":0}`))
	if err != nil || at.ConfirmText(ck.Subject) != "hyperv.vm_disk_detach:hv-guest-1" {
		t.Errorf("detach: %v %+v", err, ck)
	}
}

func TestOperationsReserveAndRefuseReservedParameters(t *testing.T) {
	c := catalog(t)
	create, _ := c.Lookup("hyperv.vhd_create")
	fixed := map[string]any{"path": `D:\VMs\a.vhdx`, "type": "fixed", "sizeMiB": int64(1024)}
	got := create.Reserve(fixed)
	if len(got) != 1 || got[0].VolumeID != "d" || got[0].Bytes != 1024<<20 {
		t.Errorf("fixed reserve: %+v", got)
	}
	if r := create.Reserve(map[string]any{"path": `D:\VMs\a.vhdx`, "type": "dynamic", "sizeMiB": int64(1024)}); len(r) != 0 {
		t.Errorf("a dynamic disk reserves its whole size: %+v", r)
	}
	if r := create.Reserve(map[string]any{"path": `not a path`, "type": "fixed", "sizeMiB": int64(1024)}); len(r) != 0 {
		t.Errorf("a bad path reserves: %+v", r)
	}
	cpy, _ := c.Lookup("hyperv.vhd_copy")
	if got := cpy.Reserve(map[string]any{"target": `E:\x.vhdx`, "sizeMiB": int64(10)}); len(got) != 1 || got[0].VolumeID != "e" || got[0].Bytes != 10<<20 {
		t.Errorf("copy reserve: %+v", got)
	}
	cv, _ := c.Lookup("hyperv.vhd_convert")
	if got := cv.Reserve(map[string]any{"target": `E:\x.vhdx`, "sizeMiB": int64(7)}); len(got) != 1 || got[0].Bytes != 7<<20 {
		t.Errorf("convert reserve: %+v", got)
	}
	if _, err := cpy.Validate(json.RawMessage(`{"opId":"` + opID + `","path":"D:\\a.vhdx","target":"D:\\b.vhdx"}`)); err == nil {
		t.Error("copy took no size")
	}
	for _, name := range []string{"vhd_create", "vhd_copy", "vhd_convert", "vhd_compact", "vhd_expand", "vhd_shrink", "vhd_merge"} {
		a, _ := c.Lookup("hyperv." + name)
		if _, err := a.Validate(json.RawMessage(`{"opId":"` + opID + `","path":"D:\\a.vhdx","_reserved":{"d":1}}`)); err == nil {
			t.Errorf("%s took a server-only parameter", name)
		}
	}
	del, _ := c.Lookup("hyperv.vhd_delete")
	if _, err := del.Validate(json.RawMessage(`{"path":"D:\\a.vhdx","_registeredVmIds":"ab"}`)); err == nil {
		t.Error("vhd_delete took _registeredVmIds from the caller")
	}
}

func TestChecks(t *testing.T) {
	if err := checkCreate(map[string]any{"path": `D:\a.vhdx`, "type": "dynamic", "sizeMiB": int64(5)}); err != nil {
		t.Error(err)
	}
	if err := checkCreate(map[string]any{"path": `D:\a.vhdx`, "type": "differencing", "parentPath": `D:\p.VHDX`}); err != nil {
		t.Error(err)
	}
	for _, p := range []map[string]any{
		{"path": `D:\a.txt`, "type": "dynamic", "sizeMiB": int64(5)},
		{"path": `D:\a.vhdx`, "type": "differencing"},
		{"path": `D:\a.vhdx`, "type": "dynamic"},
	} {
		if _, ok := apperr.As(checkCreate(p)); !ok {
			t.Errorf("accepted %v", p)
		}
	}
	if err := checkSourceTarget(map[string]any{"path": `D:\a.vhd`, "target": `D:\b.vhdx`}); err != nil {
		t.Error(err)
	}
	if ext(`D:\x\Y.VHDX`) != "vhdx" || !isDisk(`a.vhd`) || isDisk(`a.avhdx`) || isDisk(`a.iso`) {
		t.Error("ext or isDisk")
	}
	if len(reserveCreate(map[string]any{"type": "fixed"})) != 0 {
		t.Error("a fixed disk with no path reserves")
	}
}

func TestClusteredGuard(t *testing.T) {
	inv := func(string, time.Duration) (json.RawMessage, bool) {
		b, _ := json.Marshal(map[string]any{"total": 1, "truncated": false, "vms": []map[string]any{{"id": vmID, "name": "a", "state": "off", "clustered": true}}})
		return b, true
	}
	for _, a := range Actions() {
		if a.Guard == nil {
			continue
		}
		hasVM := false
		for _, p := range a.Params {
			hasVM = hasVM || p.Name == "vmId"
		}
		params := map[string]any{"path": disk}
		if hasVM {
			params["vmId"] = vmID
		}
		err := a.Guard(inv, params)
		if e, ok := apperr.As(err); ok != hasVM || (ok && e.Code != "clustered_vm") {
			t.Errorf("%s: %v", a.Name, err)
		}
	}
}

// The result types read what the scripts write, and refuse a field they do not declare.
func TestResultsAreStrict(t *testing.T) {
	c := catalog(t)
	row := `{"id":"d:\\vms\\a.vhdx","name":"a.vhdx","path":"D:\\VMs\\a.vhdx","kind":"vhdx","modified":"2026-12-12T10:00:00Z","fileSizeBytes":4194304,"format":"vhdx","type":"dynamic","sizeBytes":1073741824,"minimumSizeBytes":null,"parentPath":"","attached":false,"readable":true,"users":[{"kind":"vm","id":"` + vmID + `","name":"a"}],"unused":false}`
	ok := map[string]string{
		"vhd_list":   `{"path":"D:\\VMs\\","parent":"D:\\","items":[` + row + `],"truncated":false,"scanTruncated":false}`,
		"vhd_get":    strings.TrimSuffix(row, "}") + `,"valid":true,"chain":[{"path":"D:\\VMs\\a.vhdx","type":"dynamic","sizeBytes":1,"fileSizeBytes":1,"exists":true}]}`,
		"vhd_create": `{"opId":"` + opID + `","jobId":null,"state":"running","revision":1,"epoch":1,"alreadyStarted":false,"old":"","new":"{}"}`,
		"vhd_delete": `{"done":true,"path":"D:\\VMs\\a.vhdx","old":"{}","new":""}`,
		"vm_dvd_set": `{"done":true,"row":null,"old":"","new":"{}"}`,
	}
	for name, data := range ok {
		a, _ := c.Lookup("hyperv." + name)
		if res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`); err != nil || !res.OK {
			t.Errorf("%s: %v", name, err)
		}
		if _, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + strings.Replace(data, "{", `{"extra":1,`, 1) + `,"error":null}`); err == nil {
			t.Errorf("%s took a field it does not declare", name)
		}
	}
}

// ---- the scripts' rules (the sources are checked by the parent package's tests as well) ----

func bodies(t *testing.T) map[string]string {
	t.Helper()
	files, err := filepath.Glob(filepath.Join("src", "*"))
	if err != nil || len(files) < 15 {
		t.Fatalf("src: %v %d", err, len(files))
	}
	out := map[string]string{}
	for _, f := range files {
		b, err := os.ReadFile(f) //nolint:gosec // the package's own sources
		if err != nil {
			t.Fatal(err)
		}
		out[filepath.Base(f)] = string(b)
	}
	return out
}

// The seven writing and job actions start through Start-HvOperation with their kind; no other body does.
func TestOperationBodies(t *testing.T) {
	kinds := map[string]string{"vhd_create": "write", "vhd_copy": "write", "vhd_convert": "write", "vhd_compact": "job", "vhd_expand": "job", "vhd_shrink": "job", "vhd_merge": "job"}
	for file, s := range bodies(t) {
		name := strings.TrimSuffix(file, ".body")
		kind, op := kinds[name]
		if strings.HasSuffix(file, ".body") && op != strings.HasPrefix(s, "# @runner\n") {
			t.Errorf("%s: the runner marker is %v, want %v", file, strings.HasPrefix(s, "# @runner\n"), op)
		}
		if op && !strings.Contains(s, "Start-HvOperation '"+kind+"' '"+name+"'") {
			t.Errorf("%s does not start a %s operation", file, kind)
		}
		if op && !strings.Contains(s, "Assert-VhdNotBusy $") {
			t.Errorf("%s does not check vhd_busy before the journal write", file)
		}
		if strings.HasSuffix(file, ".body") && !op && strings.Contains(s, "Start-HvOperation") {
			t.Errorf("%s starts an operation it does not declare", file)
		}
	}
}

// Nothing here cancels a job, deletes a file but through Remove-FileSafely (and the folder it staged in), or touches a name by wildcard.
func TestNoCancelNoDirectDelete(t *testing.T) {
	del := regexp.MustCompile(`(?i)\bRemove-Item\b|\]::Delete\(|\.Delete\(`)
	cancel := regexp.MustCompile(`(?i)Cancel|Stop-Job|TerminateJob|RequestStateChange|Stop-Process|Remove-VHD|Remove-VM\b`)
	for file, s := range bodies(t) {
		for i, line := range strings.Split(s, "\n") {
			code, _, _ := strings.Cut(line, " #")
			if strings.HasPrefix(strings.TrimSpace(code), "#") {
				continue
			}
			if del.MatchString(code) {
				t.Errorf("%s:%d deletes directly: %s", file, i+1, strings.TrimSpace(line))
			}
			if cancel.MatchString(code) {
				t.Errorf("%s:%d cancels or removes: %s", file, i+1, strings.TrimSpace(line))
			}
		}
	}
	s := bodies(t)["vhd_delete.body"]
	if strings.Count(s, "= Remove-FileSafely $path") != 1 || !strings.Contains(s, "Test-Param '_registeredVmIds'") || !strings.Contains(s, "@('vhd', 'vhdx', 'iso')") {
		t.Error("vhd_delete is not Remove-FileSafely behind the registered-IDs check and the extension list")
	}
	if strings.Contains(s, "avhdx") && strings.Contains(s, "@('vhd', 'vhdx', 'avhdx'") {
		t.Error("vhd_delete takes an .avhdx")
	}
}

// Every writing step goes through the staging folder and is written down before it is written; a promote never overwrites.
func TestStepsStageAndJournalFirst(t *testing.T) {
	s := bodies(t)["steps.psm1"]
	job := s[strings.Index(s, "function Invoke-Step-write-job"):strings.Index(s, "function Test-Step-write-promote")]
	out, create := strings.Index(job, "Add-StOutput $E 'stagedFile'"), strings.Index(job, "CreateDirectory")
	save, start := strings.Index(job, "Save-OpEntry $E $false"), strings.Index(job, "Start-StImageJob")
	if out < 0 || create < out || save < out || start < save {
		t.Errorf("outputs %d, save %d, create %d, start %d", out, save, create, start)
	}
	if !strings.Contains(s, ".easyrmm-partial-") || !strings.Contains(s, "File]::Move(") || !strings.Contains(s, "-LiteralPath") {
		t.Error("staging, move or literal paths are missing")
	}
	promote := s[strings.Index(s, "function Invoke-Step-write-promote"):strings.Index(s, "function Undo-delete_staged")]
	if !strings.Contains(promote, "'exists'") || strings.Contains(promote, "Move-Item") {
		t.Error("the promote can overwrite")
	}
	for _, fn := range []string{"Undo-delete_staged", "Undo-delete_promoted", "Get-Safe-write", "Get-Safe-job", "Test-Step-write-promote", "Test-Step-job-job"} {
		if !strings.Contains(s, "function "+fn) {
			t.Errorf("no %s", fn)
		}
	}
	for _, m := range []string{"CreateVirtualHardDisk", "ConvertVirtualHardDisk", "CompactVirtualHardDisk", "ResizeVirtualHardDisk", "MergeVirtualHardDisk"} {
		if !strings.Contains(s, m) {
			t.Errorf("no call of %s", m)
		}
	}
	// compact asks for the two modes the brief names: Pretrimmed (3) and Prezeroed (4)
	if !strings.Contains(s, "$mode = 3") || !strings.Contains(s, "$mode = 4") {
		t.Error("the compact modes")
	}
}

// Every disk action refuses staging and mount-point paths, through the one path check, before it does anything else with the path.
func TestEveryPathIsChecked(t *testing.T) {
	for file, s := range bodies(t) {
		if !strings.HasSuffix(file, ".body") || file == "vm_disk_detach.body" {
			continue
		}
		if !strings.Contains(s, "Assert-DiskFile") && !strings.Contains(s, "Assert-HostPath") {
			t.Errorf("%s does not check its path", file)
		}
	}
	lib := bodies(t)["lib.txt"]
	if !strings.Contains(lib, "Assert-HostPath $Path") {
		t.Error("Assert-DiskFile does not use Assert-HostPath")
	}
}

func TestRefusalsAreTextOnly(t *testing.T) {
	// The codes this package prints: every one has a sentence in storage/refusals.ts or core/refusals.ts (the parent package checks all of them);
	// here: none is decided from message text.
	for file, s := range bodies(t) {
		if regexp.MustCompile(`(?i)\.Message\s+-(c?)(match|like|eq)`).MatchString(s) {
			t.Errorf("%s decides by a message", file)
		}
	}
}
