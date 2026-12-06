// Package hostrun is what a Windows module needs to run something on a computer that survives the agent, the server and a
// restart (package HR of the firewall, SSH and AD CS plan, section 2.3). It was Hyper-V's host pieces and is now shared:
//
//   - src/lib.txt: a journal in the registry (one JSON value per entry, written and flushed under a machine-wide mutex), a
//     protected folder under %ProgramFiles%\EasyRMM, and the SYSTEM scheduled task that runs a pinned file from it after an
//     inline check of the folder's owner and access list and the file's SHA-256 (exit code 9 on any difference). Every helper takes a
//     root: HyperV, Change or CA.
//   - src/change.txt: keep-or-revert. A change is armed on the computer before anything is altered, a task puts it back unless it
//     is kept, and there is one open change per computer. The firewall wizard and the foreign-rule edits use it; so will the Hyper-V
//     switch revert.
//
// Both are PowerShell text that a module's gen.sh puts in front of its scripts, through prefix.py (every variable gets an "fn_"
// prefix, so the AST check's taint follow cannot meet a helper's local). The Go side holds the names and values the PowerShell and the
// rest of the product must agree on, and the tests that keep them so.
package hostrun

import _ "embed"

// Lib is the shared library (journal, mutex, folder, file and task helpers).
//
//go:embed src/lib.txt
var Lib string

// Change is the keep-or-revert library. It needs Lib.
//
//go:embed src/change.txt
var Change string

// RunnerHead and RunnerTail are the text before and after a module's runner file: its libraries and its restore functions go
// between them.
//
//go:embed src/runner_head.txt
var RunnerHead string

//go:embed src/runner_tail.txt
var RunnerTail string

// The roots. Each is the name of HKLM:\SOFTWARE\EasyRMM\<root> and of %ProgramFiles%\EasyRMM\<root>.
const (
	RootHyperV = "HyperV"
	RootChange = "Change"
	RootCA     = "CA"
)

// What a root's folder and registry key are protected with: SYSTEM and Administrators only.
const (
	FolderACL   = "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
	RegistryACL = "D:PAI(A;CI;KA;;;SY)(A;CI;KA;;;BA)"
)

// ExitTampered is the code a task's inline check ends with when the folder's owner or access list, or the file's SHA-256, is not
// what the task pinned.
const ExitTampered = 9

// Names on the computer. The change lock is the one the plan names; Hyper-V's journal mutex keeps its own name.
const (
	ChangeMutex      = `Global\EasyRMM-Change`
	HyperVMutex      = `Global\EasyRMM-HyperV-Journal`
	HyperVRunnerTask = "EasyRMM Hyper-V runner"
	// ChangeTaskPrefix is followed by the first 8 characters of the change's opId.
	ChangeTaskPrefix = "EasyRMM change revert "
	// CATaskPrefix is followed by the first 8 characters of the restore's opId (a CA restore, C1).
	CATaskPrefix = "EasyRMM CA restore "
)

// The states of a change's record on the computer. They are the states of the server's device_changes (server/internal/changes)
// that a computer reports: "arming" is what the computer shows while the change is being armed and the server sees as unknown.
const (
	StateArming       = "arming"
	StateArmed        = "armed"
	StateKept         = "kept"
	StateReverting    = "reverting"
	StateReverted     = "reverted"
	StateRevertFailed = "revert_failed"
	// StateUnknown is what a status answers for a change the computer has no record of (or one still arming).
	StateUnknown = "unknown"
)

// The codes Install-ChangeRevert, Invoke-ChangeKeep and Invoke-ChangeRevertNow answer with.
const (
	CodeRevertPending     = "revert_pending"
	CodeRevertUnavailable = "revert_unavailable"
	CodeAlreadyStarted    = "already_started"
	CodeAlreadyReverted   = "already_reverted"
	CodeKept              = "kept"
	CodeReverting         = "reverting"
	CodeRevertDue         = "revert_due"
)

// Why a change cannot be armed (the reason of revert_unavailable).
const (
	ReasonAllSigned    = "all_signed"
	ReasonFilesChanged = "files_changed"
	ReasonFolderACL    = "folder_acl"
	ReasonNotArmed     = "not_armed"
	ReasonProbeFailed  = "probe_failed"
)
