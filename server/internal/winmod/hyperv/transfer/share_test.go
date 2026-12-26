package transfer

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The rule of a folder on a share (ADR-0115 section 5): a server, a share that is not administrative, at least one folder, plain names.
func TestCheckSharePath(t *testing.T) {
	for _, good := range []string{`\\fs1\exports\web`, `\\FS1.corp.example\data$\Hyper-V exports`, `\\fs1\exports\a\b\c`, `\\fs1\exports\web\`} {
		if why := CheckSharePath(good); why != "" {
			t.Errorf("%s refused: %s", good, why)
		}
	}
	for _, bad := range []string{
		`\\fs1\exports`, `\\fs1\C$\a`, `\\fs1\ADMIN$\a`, `\\fs1\IPC$\a`, `\\fs1\print$\a`, `D:\a`, `fs1\exports\a`, `\\?\C:\a\b`, `\\.\pipe\a`,
		`\\fs1\exports\..\a`, `\\fs1\exports\.\a`, `\\fs1\exports\a.`, `\\fs1\exports\a `, `\\fs1\exports\a*`, `\\fs1\exports\a[1]`,
		`\\fs1\exports\a:stream`, `\\fs1\exports/a\b`, `\\fs1\exports\PROGRA~1`, `\\fs1\exports\.easyrmm-partial-12345678\a`,
		`\\fs1\exports\` + strings.Repeat("a", 260),
	} {
		if CheckSharePath(bad) == "" {
			t.Errorf("%s accepted", bad)
		}
	}
	if s, ok := ShareServer(`\\HV1\exports\web`); !ok || s != "HV1" {
		t.Errorf("server %q %v", s, ok)
	}
	if _, ok := ShareServer(`\\HV1\C$\x`); ok {
		t.Error("an administrative share has a server")
	}
}

func TestShareActions(t *testing.T) {
	c := catalog(t)
	exp, _ := c.Lookup(ActionExportShare)
	if !exp.Destructive || !exp.NeedsStepUp() || exp.Permission != rbac.PermHyperVManage || exp.Operation != "write" || exp.Subject != "vmName" || exp.Guard == nil {
		t.Errorf("export to a share is not tier 3 manage: %+v", exp)
	}
	chk, _ := c.Lookup(ActionShareCheck)
	if chk.Changes || chk.Operation != "" || !chk.Gated || chk.Permission != rbac.PermHyperVManage {
		t.Errorf("the check of a share is not a gated read: %+v", chk)
	}
	good := `{"vmId":"` + vmID + `","vmName":"a","path":"\\\\fs1\\s\\f","shareDeviceId":"` + ckID + `","sizeMb":5,"opId":"` + opID + `"}`
	if _, err := validate(t, "vm_export_share", good); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{
		strings.Replace(good, `\\\\fs1\\s\\f`, `D:\\f`, 1),
		strings.Replace(good, `"shareDeviceId":"`+ckID+`",`, "", 1),
		strings.Replace(good, `"opId"`, `"_requireEncryption":false,"opId"`, 1),
	} {
		if _, err := validate(t, "vm_export_share", bad); err == nil {
			t.Errorf("took %s", bad)
		}
	}
}

// Mode copy needs a share, its computer and a local folder; every other import takes none of them.
func TestImportModes(t *testing.T) {
	copyReq := `{"path":"\\\\fs1\\s\\web","vmName":"a","mode":"copy","destination":"D:\\VMs","shareDeviceId":"` + ckID + `","idMode":"newId","sizeMb":2,"opId":"` + opID + `"}`
	ck, err := validate(t, "vm_import", copyReq)
	if err != nil {
		t.Fatal(err)
	}
	if ck.Subject != "a" {
		t.Errorf("subject %q", ck.Subject)
	}
	for field, bad := range map[string]string{
		"params.path":          strings.Replace(copyReq, `\\\\fs1\\s\\web`, `D:\\web`, 1),
		"params.destination":   strings.Replace(copyReq, `"destination":"D:\\VMs",`, "", 1),
		"params.shareDeviceId": strings.Replace(copyReq, `"shareDeviceId":"`+ckID+`",`, "", 1),
		"params.mode":          `{"path":"D:\\web","vmName":"a","destination":"D:\\VMs","opId":"` + opID + `"}`,
	} {
		_, err := validate(t, "vm_import", bad)
		if e, ok := apperr.As(err); !ok || e.Fields[field] == "" {
			t.Errorf("%s: %v", field, err)
		}
	}
	a, _ := catalog(t).Lookup(ActionImport)
	got := a.Reserve(map[string]any{"mode": "copy", "path": `\\fs1\s\web`, "destination": `E:\VMs`, "sizeMb": int64(3)})
	if len(got) != 1 || got[0].VolumeID != "e" || got[0].Bytes != 3<<20 {
		t.Errorf("a copy reserves %+v", got)
	}
}

const (
	shareFrom = "# ==== share export and import with copy (W3-5)"
	shareTo   = "# ==== end of the share block ===="
)

func between2(t *testing.T, s, from, to string) string {
	t.Helper()
	i, j := strings.Index(s, from), strings.Index(s, to)
	if i < 0 || j < i {
		t.Fatalf("no block %s", from)
	}
	return s[i:j]
}

func TestShareBlockIsIdentical(t *testing.T) {
	if between2(t, lib(t), shareFrom, shareTo) != between2(t, steps(t), shareFrom, shareTo) {
		t.Fatal("the share block of src/lib.txt and src/steps.psm1 differ")
	}
}

// The deletion on a share: only inside the operation's own staging folder, only after every check, and never through a link.
func TestShareRollbackStaysInItsFolder(t *testing.T) {
	s := steps(t)
	undo := between(t, s, "function Undo-delete_share_staged", "\n# =====")
	for _, want := range []string{"Get-SharePathReason $folder $false", `'\\\.easyrmm-partial-[0-9a-f]{8}$'`, "Test-ShareLinkUnder $folder", "Test-LinkItem $stage",
		"$tree.links.Count -gt 0", "StartsWith($inside", "Test-ExportFileKind", "Remove-TxOwnedFile ([string]$f) $stage"} {
		if !strings.Contains(undo, want) {
			t.Errorf("the roll back of a share export lacks %s", want)
		}
	}
	// every check comes before the first delete
	before(t, undo, "$tree.links.Count -gt 0", "Remove-TxOwnedFile")
	before(t, undo, "Stop-With 'vhd_in_use'", "Remove-TxOwnedFile")
	owned := between(t, s, "function Remove-TxOwnedFile", "function Remove-TxEmptyFolder")
	before(t, owned, "StartsWith(", "[System.IO.File]::Delete")
	before(t, owned, "Test-LinkItem", "[System.IO.File]::Delete")
	if !strings.Contains(between(t, s, "function Remove-TxEmptyFolder", "function Stop-ImportHashMismatch"), "Delete($Folder, $false)") {
		t.Error("a folder is deleted with what is in it")
	}
	// the copy's roll back asks who uses every file before it deletes any
	del := between(t, s, "function Undo-delete_copy", "function Get-Safe-import_copy")
	before(t, del, "Get-DiskUsers", "Remove-TxOwnedFile $path")
}

func TestShareSequences(t *testing.T) {
	exp := body(t, "vm_export_share")
	for _, want := range []string{"name = 'job'", "writing = $true", "rollback = 'delete_share_staged'", "name = 'manifest'", "name = 'promote'",
		"Start-HvOperation 'write' 'vm_export_share'", "Get-SharePathReason", "Assert-ShareEncryption"} {
		if !strings.Contains(exp, want) {
			t.Errorf("vm_export_share lacks %s", want)
		}
	}
	// A failed export to a share can always be rolled back: nothing of it may be deleted any other way.
	if strings.Contains(exp, "onFail = 'end'") {
		t.Error("a step of the export to a share ends the operation, which would leave its staging folder for good")
	}
	imp := body(t, "vm_import")
	order := []string{"name = 'copy'", "name = 'complete'", "name = 'verify'", "name = 'promote'", "name = 'define'", "name = 'check_disks'", "name = 'adapters'", "name = 'realize'", "Start-HvOperation 'import_copy' 'vm_import'"}
	for i := 1; i < len(order); i++ {
		before(t, imp, order[i-1], order[i])
	}
	verify := between(t, steps(t), "function Work-import_copy-verify", "function Test-Step-import_copy-promote")
	for _, want := range []string{"Get-TxSha256", "import_size_mismatch", "Test-VHD"} {
		if !strings.Contains(verify, want) {
			t.Errorf("verify lacks %s", want)
		}
	}
}

// The output a real host gave for an export on a share (lab, 2026-12-26).
func TestShareCheckResult(t *testing.T) {
	a, _ := catalog(t).Lookup(ActionShareCheck)
	out := `{"ok":true,"version":1,"data":{"name":"web-1","id":"39fc4026-b263-4e05-84a3-330403ce3d8e","generation":2,"idInUse":false,"files":4,"totalBytes":8479266,"encryption":"encrypted","missing":[]},"error":null}`
	res, err := a.ParseResult(winmod.ResultPrefix + out)
	if err != nil || !res.OK {
		t.Fatalf("%v", err)
	}
}
