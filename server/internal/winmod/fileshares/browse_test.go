package fileshares

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func TestUnsafeBrowsePath(t *testing.T) {
	for p, want := range map[string]bool{
		`C:\Windows`: true, `c:\windows\system32`: true, `D:\Windows`: true, `C:\Program Files`: true, `C:\Program Files (x86)\App`: true,
		`D:\System Volume Information`: true, `C:\$Recycle.Bin`: true, `D:\Shares\SYSVOL`: true, `D:\EasyRMM Agent`: true,
		`D:\data\easypatch\x`: true, `C:\PROGRA~1`: true, `C:`: true, ``: true,
		// A disk is browsed into; a folder that only looks like a protected one is fine.
		`C:\`: false, `D:\`: false, `C:\Users`: false, `C:\Users\Public`: false, `D:\Shares\Data`: false,
		`D:\Data\Windows`: false, `D:\Windowsold`: false, `E:\Program Files Backup`: false,
	} {
		if got := UnsafeBrowsePath(p); got != want {
			t.Errorf("UnsafeBrowsePath(%q) = %v, want %v", p, got, want)
		}
	}
}

// What the share form refuses as a pick must not be offered by the browser as something to open and then share.
func TestBrowseRefusesWhatSharingRefuses(t *testing.T) {
	for _, p := range []string{`C:\Windows`, `C:\Windows\System32`, `D:\Shares\SYSVOL`} {
		if unsafePath(p) && !UnsafeBrowsePath(p) {
			t.Errorf("%s cannot be shared, yet it is listed", p)
		}
	}
	if !unsafePath(`D:\`) || UnsafeBrowsePath(`D:\`) {
		t.Error("a drive root is browsed into and is never a pick")
	}
}

func TestFolderBrowseAction(t *testing.T) {
	c := catalog(t)
	a, ok := c.Lookup("file_shares.folder_browse")
	if !ok {
		t.Fatal("no folder_browse")
	}
	if a.Changes || a.Destructive || a.Confirm || a.Permission != rbac.PermSharesManage || a.Keep > 15*60*1e9 {
		t.Errorf("a read for the people who may share, kept for minutes: %+v", a)
	}
	// Read only: no cmdlet or method that creates, changes or removes anything, and no way into a file.
	own := library("folder_browse.ps1")
	for _, banned := range []string{"New-Item", "Set-Content", "Set-Acl", "Set-Item", "Remove-", "Add-", "Rename-", "Move-", "Copy-", "Out-File", "Invoke-", "Start-", "Get-Content", "EnumerateFiles", "GetFiles", "-Recurse", "icacls", "takeown", "Delete(", "WriteAll", "CreateDirectory"} {
		if strings.Contains(own, banned) {
			t.Errorf("folder_browse names %s", banned)
		}
	}
	body := Script("folder_browse")
	for _, need := range []string{"EnumerateDirectories", "ReparsePoint", "SYSVOL", "EasyRMM", "EasyPatch", "Program Files", "'Windows'", "Hidden", "Stop-Result 'protected_path'"} {
		if !strings.Contains(body, need) {
			t.Errorf("the script lacks %s", need)
		}
	}
}

func TestFolderBrowseParamsAndRefusals(t *testing.T) {
	c := catalog(t)
	for _, tc := range []struct{ params, want string }{
		{`{}`, ""},
		{`{"path":"C:\\"}`, ""},
		{`{"path":"D:\\Shares\\Data"}`, ""},
		{`{"path":"C:\\Windows"}`, "protected_path"},
		{`{"path":"c:\\windows\\system32"}`, "protected_path"},
		{`{"path":"C:\\Program Files"}`, "protected_path"},
		{`{"path":"D:\\EasyRMM"}`, "protected_path"},
		{`{"path":"D:\\x\\SYSVOL"}`, "protected_path"},
		{`{"path":"C:\\PROGRA~1"}`, "protected_path"},
		{`{"path":"..\\x"}`, "validation_failed"},
		{`{"path":"C:\\a\\..\\Windows"}`, "validation_failed"},
		{`{"path":"D:\\x","recurse":true}`, "validation_failed"},
		{`{"path":"a;b"}`, "validation_failed"},
	} {
		if got := refused(t, c, "folder_browse", tc.params); got != tc.want {
			t.Errorf("%s: refused %q, want %q", tc.params, got, tc.want)
		}
	}
}

func TestFolderBrowseResultDecodes(t *testing.T) {
	c := catalog(t)
	a, _ := c.Lookup("file_shares.folder_browse")
	line := winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"path":"D:\\","parent":"","volumes":[{"path":"D:\\","label":"Data","freeBytes":5,"sizeBytes":10}],"defaults":[],"items":[{"name":"Shares","path":"D:\\Shares","kind":"folder"}],"truncated":false},"error":null}`
	res, err := a.ParseResult(line)
	if err != nil || !res.OK || res.Count != 1 {
		t.Fatalf("%v %+v", err, res)
	}
	if _, err := a.ParseResult(strings.Replace(line, `"truncated"`, `"extra":1,"truncated"`, 1)); err == nil {
		t.Error("an unknown field was accepted")
	}
}
