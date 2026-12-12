package agentproto

import (
	"encoding/json"
	"strings"
)

// Native handlers (ADR-0073 as amended by ADR-0081): a job of shell ShellNative
// names one of these in its Script. The agent runs only handlers it was built
// with and answers with the same one result line a script prints, so the
// server records it as it records any action's.
const (
	// NativeBitLockerEnable turns BitLocker on through the verified-escrow
	// gate: the recovery password is escrowed and verified before encryption
	// starts.
	NativeBitLockerEnable = "bitlocker.enable"
	// NativeBitLockerEnableVersion is the action's version, which the result
	// line carries and the server checks.
	NativeBitLockerEnableVersion = 1
)

// The other BitLocker actions (ADR-0081 amendment, 2026-12-12). Each is native
// for the same reason as enable: a recovery password passes from the computer to
// the escrow route and nowhere else. None of them returns a key.
const (
	// NativeBitLockerSuspend suspends the volume's protectors for a number of
	// restarts (0 until resumed); NativeBitLockerResume turns them on again.
	NativeBitLockerSuspend = "bitlocker.suspend"
	NativeBitLockerResume  = "bitlocker.resume"
	// NativeBitLockerDecrypt starts turning BitLocker off for the volume.
	NativeBitLockerDecrypt = "bitlocker.decrypt"
	// NativeBitLockerRecovery adds a recovery password (or replaces the
	// existing ones) and escrows it, verified, before anything else changes.
	NativeBitLockerRecovery = "bitlocker.recovery"
	// NativeBitLockerBackup backs the recovery passwords up to AD DS or Entra ID.
	NativeBitLockerBackup = "bitlocker.backup"
	// NativeBitLockerChangeVersion is the version of all of the above.
	NativeBitLockerChangeVersion = 1
)

// Targets of NativeBitLockerBackup and modes of NativeBitLockerRecovery.
const (
	BackupADDS  = "adds"
	BackupEntra = "entra"
	RecoveryAdd = "add"
	// RecoveryReplace adds a new password and, once it is verified, removes
	// the others.
	RecoveryReplace = "replace"
)

// BitLockerChangeParams are the parameters of the actions above. Computer is
// the typed confirmation, compared again on the computer.
type BitLockerChangeParams struct {
	Computer string `json:"computer"`
	Volume   string `json:"volume"`
	// Reboots is the number of restarts a suspension lasts (0 to 15; 0 until resumed).
	Reboots int `json:"reboots,omitempty"`
	// Mode is RecoveryAdd or RecoveryReplace.
	Mode string `json:"mode,omitempty"`
	// Target is BackupADDS or BackupEntra.
	Target string `json:"target,omitempty"`
}

// BitLockerChangeResult is the data of a successful action above; it holds no key.
type BitLockerChangeResult struct {
	Volume string `json:"volume"`
	// Done says in a word what was done ("suspended", "resumed", "decrypting",
	// "added", "replaced", "backed_up").
	Done string `json:"done"`
	// Escrow is "verified" for a recovery password the action made.
	Escrow string `json:"escrow,omitempty"`
	// Count is how many protectors were backed up, or removed by a replacement.
	Count int `json:"count,omitempty"`
}

// NativeResultPrefix starts the last line of a native handler's output (the
// winmod framework's, ADR-0073).
const NativeResultPrefix = "EASYRMM-WINMOD-RESULT-V1 "

// BitLockerEnableParams are the parameters of NativeBitLockerEnable.
type BitLockerEnableParams struct {
	// Computer is the computer's name, confirmed by the person; the server
	// compared it with the real one and the agent compares it again.
	Computer string `json:"computer"`
	// Volume is the drive letter with its colon, such as "C:".
	Volume string `json:"volume"`
	// Encryption is "used_space" (the default) or "full".
	Encryption string `json:"encryption,omitempty"`
	// Protector is "tpm" (the default) or "tpm_pin": the TPM and a starting
	// PIN the person types at every start.
	Protector string `json:"protector,omitempty"`
	// Pin is the one-time starting PIN of "tpm_pin" (6 to 20 digits). It
	// reaches the agent as a sealed secret of the job, goes in-process to
	// WMI and is never logged, kept or sent back.
	Pin string `json:"pin,omitempty"`
}

// String hides the PIN, so a log line that prints the parameters cannot show it.
func (p BitLockerEnableParams) String() string {
	pin := ""
	if p.Pin != "" {
		pin = "(secret)"
	}
	return "{computer:" + p.Computer + " volume:" + p.Volume + " encryption:" + p.Encryption + " protector:" + p.Protector + " pin:" + pin + "}"
}

// BitLockerEnableResult is the data of a successful NativeBitLockerEnable.
type BitLockerEnableResult struct {
	Volume     string `json:"volume"`
	Escrow     string `json:"escrow"`
	Encryption string `json:"encryption"`
	Mode       string `json:"mode"`
	// Protector is the protector added beside the recovery password: "tpm" or "tpm_pin".
	Protector string `json:"protector,omitempty"`
}

// NativeResult is the one result line of a native handler: ok with data, or
// not ok with a short code and a message. It never carries a secret.
func NativeResult(version int, data any, code, message string) string {
	env := map[string]any{"ok": code == "", "version": version}
	if code == "" {
		env["data"] = data
	} else {
		msg := []rune(message)
		if len(msg) > 400 {
			msg = msg[:400]
		}
		env["error"] = map[string]string{"code": code, "message": strings.TrimSpace(string(msg))}
	}
	b, err := json.Marshal(env)
	if err != nil {
		b = []byte(`{"ok":false,"version":` + "0" + `,"error":{"code":"internal","message":"The result could not be written."}}`)
	}
	return NativeResultPrefix + string(b) + "\n"
}

// NativeAgentRestart restarts the EasyRMM agent through the computer's service
// manager and reports once it is up again. The agent refuses while it updates.
const (
	NativeAgentRestart = "agent.restart"
	// NativeAgentRestartVersion is the action's version, which the result
	// line carries.
	NativeAgentRestartVersion = 1
	// ReasonAgentUpdating is the code of a restart refused because the agent
	// is updating.
	ReasonAgentUpdating = "agent_updating"
)

// NativeDiskSelfTest runs a drive self-test on a Windows computer through the
// storage APIs the agent already reads disk health with (ADR-0065, slice 7):
// it starts the drive's own short or extended self-test, or reads its log.
// Nothing else is sent to the drive.
const (
	NativeDiskSelfTest = "disk.selftest"
	// NativeDiskSelfTestVersion is the action's version, which the result
	// line carries.
	NativeDiskSelfTestVersion = 1
)

// The actions of NativeDiskSelfTest.
const (
	SelfTestShort    = "short"
	SelfTestExtended = "extended"
	SelfTestLog      = "log"
)

// DiskSelfTestParams are the parameters of NativeDiskSelfTest.
type DiskSelfTestParams struct {
	// Action is SelfTestShort, SelfTestExtended or SelfTestLog.
	Action string `json:"action"`
	// Disk is the inventory's name for the disk, PhysicalDriveN.
	Disk string `json:"disk"`
}

// DiskSelfTestResult is the data of a successful NativeDiskSelfTest.
type DiskSelfTestResult struct {
	Action string `json:"action"`
	Disk   string `json:"disk"`
	// Started: the drive accepted the command to start a test.
	Started bool `json:"started,omitempty"`
	// Entries are the log's entries, the latest first (log only).
	Entries []SelfTestEntry `json:"entries,omitempty"`
}

// SelfTestEntry is one entry of a drive's self-test log.
type SelfTestEntry struct {
	// Test is "short", "extended" or "other".
	Test string `json:"test"`
	// Outcome is "passed", "failed", "aborted" or "running".
	Outcome string `json:"outcome"`
	// Hours is the drive's power-on hours when the test ended; -1 if the
	// log does not say.
	Hours int64 `json:"hours"`
}
