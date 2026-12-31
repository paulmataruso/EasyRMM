package hyperv

import (
	"regexp"
	"strconv"
	"strings"
	"testing"
)

var (
	deleting = regexp.MustCompile(`(?i)\bRemove-Item\b|\]::Delete\(|\.Delete\(`)
	function = regexp.MustCompile(`^function\s+([A-Za-z][A-Za-z0-9-]*)`)
	// The only functions that delete a file or a folder (ADR-0099 section 1b.7): Remove-FileSafely and Remove-OwnFile delete files,
	// Remove-FolderIfEmpty an empty folder. The registry helpers delete journal keys, not files.
	//
	// Two more delete, and run in a virtual machine, never on the host: the agent install's guest functions (ADR-0104). They remove only what
	// one install made, by its install ID, in the guest's own temp folder; the host's script sends them to the guest as text.
	//
	// Two more delete inside an operation's own folder only, on a share or of an import's local copy (ADR-0115 sections 1.5 and 5), where
	// Remove-FileSafely cannot be used: a share is not a local disk, and a copy's files are named by an ID the server lists. The transfer
	// package's tests hold them to their checks.
	//
	// Remove-ImportStrays deletes the copied configuration files an import with a new ID leaves under the exported machine's ID, which
	// the server may list as registered elsewhere; only what Get-ImportStrays names (the transfer package's tests hold its checks).
	//
	// Remove-MadeFolders takes away, on a share, a folder the operation itself made and wrote down: not through a link, and only while it
	// is empty (the delete is not recursive).
	//
	// Three delete a key from the machine key store, never a file (ADR-0115 section 8.5): the guardian copy's one-time key, by its exact
	// name, when its receive is done with it (Remove-GdKey) or has ended (Remove-OpEntryKeys), and the private key of a certificate the
	// copy imported, when the import is undone or the guardian is removed (Remove-GdPrivateKey). The guardian package's tests hold them.
	mayDelete = map[string]bool{"Remove-FileSafely": true, "Remove-OwnFile": true, "Remove-FolderIfEmpty": true,
		"Invoke-GuestInstallBlock": true, "Invoke-GuestCleanupBlock": true, "Remove-TxOwnedFile": true, "Remove-TxEmptyFolder": true,
		"Remove-ImportStrays": true, "Remove-MadeFolders": true, "Remove-GdKey": true, "Remove-OpEntryKeys": true, "Remove-GdPrivateKey": true}
)

// deletesOutsideTheHelpers lists the lines that delete from a function that may not.
func deletesOutsideTheHelpers(name, src string) []string {
	var bad []string
	fn := ""
	for i, line := range strings.Split(src, "\n") {
		if m := function.FindStringSubmatch(line); m != nil {
			fn = m[1]
		}
		code, _, _ := strings.Cut(line, " #")
		if strings.HasPrefix(strings.TrimSpace(code), "#") || !deleting.MatchString(code) {
			continue
		}
		if !mayDelete[fn] {
			bad = append(bad, name+":"+strconv.Itoa(i+1)+": "+strings.TrimSpace(line))
		}
	}
	return bad
}

// Only two helpers delete files, and one an empty folder: no other function of the module deletes anything.
func TestOnlyTheHelpersDelete(t *testing.T) {
	for f, s := range sources(t) {
		for _, b := range deletesOutsideTheHelpers(f, s) {
			t.Errorf("a delete outside Remove-FileSafely, Remove-OwnFile and Remove-FolderIfEmpty: %s", b)
		}
	}
	if len(deletesOutsideTheHelpers("x", "function Remove-Thing {\n    Remove-Item -LiteralPath $x\n}\n")) != 1 ||
		len(deletesOutsideTheHelpers("x", "function Remove-Thing {\n    [System.IO.File]::Delete($x)\n}\n")) != 1 ||
		len(deletesOutsideTheHelpers("x", "function Remove-FileSafely {\n    [System.IO.File]::Delete($x)\n}\n")) != 0 {
		t.Error("the delete check does not see what it should")
	}
}

// Every VMMS job is read through CIM_ConcreteJob, in hvlib's readers: no other job class is named anywhere else (the cancel table
// of the ops package names the classes it allows, as text to compare).
func TestJobsAreReadThroughOneClass(t *testing.T) {
	jobClass := regexp.MustCompile(`Msvm_(Concrete|Storage|Migration)Job`)
	for f, s := range sources(t) {
		if strings.HasPrefix(f, "hvlib/") {
			continue
		}
		for i, line := range strings.Split(s, "\n") {
			code, _, _ := strings.Cut(line, " #")
			if strings.HasPrefix(strings.TrimSpace(code), "#") || !jobClass.MatchString(code) {
				continue
			}
			if strings.Contains(code, "$class -eq") && strings.HasPrefix(f, "ops/") {
				continue
			}
			t.Errorf("%s:%d names a job class; read jobs with Get-JobById or Get-JobRows: %s", f, i+1, strings.TrimSpace(line))
		}
	}
	if !strings.Contains(sources(t)["hvlib/src/lib.txt"], "-ClassName CIM_ConcreteJob") {
		t.Error("hvlib does not read jobs through CIM_ConcreteJob")
	}
}

// A long operation is never started with a background job, a thread job, a runspace or -AsJob: Hyper-V owns it (rule 1). The one
// runspace is Test-ShareAnswers: a read-only Test-Path of a share, so that it can be given a time limit.
func TestNoBackgroundJobs(t *testing.T) {
	bad := regexp.MustCompile(`(?i)\bStart-Job\b|\bStart-ThreadJob\b|-AsJob\b|\[powershell\]::Create|RunspaceFactory`)
	for f, s := range sources(t) {
		fn := ""
		for i, line := range strings.Split(s, "\n") {
			if m := function.FindStringSubmatch(line); m != nil {
				fn = m[1]
			}
			code, _, _ := strings.Cut(line, " #")
			if f == "ops/src/lib.txt" && fn == "Test-ShareAnswers" && strings.TrimSpace(code) == "$probe = [PowerShell]::Create()" {
				continue
			}
			if !strings.HasPrefix(strings.TrimSpace(code), "#") && bad.MatchString(code) {
				t.Errorf("%s:%d starts work in the background: %s", f, i+1, strings.TrimSpace(line))
			}
		}
	}
}
