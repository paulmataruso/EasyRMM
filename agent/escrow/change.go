package escrow

import (
	"context"
	"slices"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// This file is BitLocker's other actions (ADR-0081, amended 2026-12-12):
// suspend, resume, turn off, add or replace a recovery password, and back the
// recovery passwords up to AD DS or Entra ID. Like enable they are agent code
// and not scripts, and none of them ever returns, logs or prints a key. A
// recovery password the agent makes goes through addEscrowedPassword, so a
// volume is never left with one that is not escrowed and verified; replacing
// removes the old ones only after the new one is verified.

// Codes of these actions, besides enable's.
const (
	codeNotOn        = "not_encrypted"
	codeNotJoined    = "not_joined"
	codeNoRecovery   = "no_recovery_password"
	codeBackupFailed = "backup_failed"
	codeChangeFailed = "change_failed"
	codeBusyConvert  = "already_decrypting"
	// maxSuspendReboots is Windows' limit for DisableKeyProtectors.
	maxSuspendReboots = 15
)

// ChangeBitLocker runs one of the actions of agentproto.NativeBitLocker*
// (action names the handler) on a volume and returns the one result line.
func (a *Agent) ChangeBitLocker(ctx context.Context, action string, p agentproto.BitLockerChangeParams) string {
	fail := func(code, msg string) string {
		return agentproto.NativeResult(agentproto.NativeBitLockerChangeVersion, nil, code, msg)
	}
	ok := func(done string, r agentproto.BitLockerChangeResult) string {
		r.Volume, r.Done = p.Volume, done
		return agentproto.NativeResult(agentproto.NativeBitLockerChangeVersion, r, "", "")
	}
	if a.Manager == nil {
		return fail(codeUnsupported, "This agent cannot manage BitLocker.")
	}
	if bad := checkChange(action, p); bad != "" {
		return fail(codeBadParams, bad)
	}
	// The same lock the periodic sync holds, so that a password is never
	// escrowed twice at once.
	if action == agentproto.NativeBitLockerRecovery {
		if code, msg := a.lockSync(ctx); code != "" {
			return fail(code, msg)
		}
		defer a.busy.Store(false)
	}
	pre, err := a.Manager.Preconditions(ctx)
	switch {
	case err != nil:
		return fail(codeUnsupported, "BitLocker's state could not be read on this computer. Nothing was changed.")
	case !strings.EqualFold(strings.TrimSpace(pre.Computer), strings.TrimSpace(p.Computer)):
		return fail(codeWrongComputer, "The name typed is not this computer's name. Nothing was changed.")
	}
	vol, err := a.Manager.Volume(ctx, p.Volume)
	switch {
	case err != nil:
		return fail(codeUnsupported, "The volume could not be read. Nothing was changed.")
	case vol == nil:
		return fail(codeNoVolume, "That volume is not on this computer. Nothing was changed.")
	case vol.Status == "decrypted" && !vol.AnyProtectors:
		return fail(codeNotOn, "BitLocker is not on this volume. Nothing was changed.")
	}
	switch action {
	case agentproto.NativeBitLockerSuspend:
		if err := a.Manager.SetProtection(ctx, vol.ID, false, p.Reboots); err != nil {
			a.Log.Warn("suspending BitLocker failed", "error", err)
			return fail(codeChangeFailed, "BitLocker could not be suspended on this volume.")
		}
		a.forceReport()
		return ok("suspended", agentproto.BitLockerChangeResult{})
	case agentproto.NativeBitLockerResume:
		if err := a.Manager.SetProtection(ctx, vol.ID, true, 0); err != nil {
			a.Log.Warn("resuming BitLocker failed", "error", err)
			return fail(codeChangeFailed, "BitLocker could not be resumed on this volume.")
		}
		a.forceReport()
		return ok("resumed", agentproto.BitLockerChangeResult{})
	case agentproto.NativeBitLockerDecrypt:
		if vol.Status == "decrypting" {
			return fail(codeBusyConvert, "This volume is already being decrypted. Nothing was changed.")
		}
		if err := a.Manager.Decrypt(ctx, vol.ID); err != nil {
			a.Log.Warn("decrypting a volume failed", "error", err)
			return fail(codeChangeFailed, "Decryption could not be started on this volume.")
		}
		a.forceReport()
		return ok("decrypting", agentproto.BitLockerChangeResult{})
	case agentproto.NativeBitLockerBackup:
		return a.backup(ctx, p, pre, vol, fail, ok)
	default: // NativeBitLockerRecovery
		return a.recovery(ctx, p, vol, fail, ok)
	}
}

// checkChange is the agent's own check of the parameters.
func checkChange(action string, p agentproto.BitLockerChangeParams) string {
	if p.Computer == "" || len(p.Volume) != 2 || p.Volume[1] != ':' {
		return "The action's parameters are not valid."
	}
	switch action {
	case agentproto.NativeBitLockerSuspend:
		if p.Reboots < 0 || p.Reboots > maxSuspendReboots {
			return "A suspension lasts 0 to 15 restarts."
		}
	case agentproto.NativeBitLockerResume, agentproto.NativeBitLockerDecrypt:
	case agentproto.NativeBitLockerRecovery:
		if p.Mode != agentproto.RecoveryAdd && p.Mode != agentproto.RecoveryReplace {
			return "The mode is not one this agent knows."
		}
	case agentproto.NativeBitLockerBackup:
		if p.Target != agentproto.BackupADDS && p.Target != agentproto.BackupEntra {
			return "The backup target is not one this agent knows."
		}
	default:
		return "The action is not one this agent knows."
	}
	return ""
}

// lockSync waits for the periodic sync to end and holds it off. It returns a
// refusal's code and message, or none once the lock is held.
func (a *Agent) lockSync(ctx context.Context) (code, msg string) {
	deadline := time.Now().Add(escrowWait)
	for !a.busy.CompareAndSwap(false, true) {
		if time.Now().After(deadline) || ctx.Err() != nil {
			return codeBusy, "The agent was busy escrowing keys. Nothing was changed; try again."
		}
		time.Sleep(200 * time.Millisecond)
	}
	return "", ""
}

// backup backs up every recovery password of the volume to AD DS or Entra ID.
// Windows sends the key; the agent reads none and the result holds none.
func (a *Agent) backup(ctx context.Context, p agentproto.BitLockerChangeParams, pre Preconditions, vol *VolumeInfo, fail func(code, msg string) string, ok func(string, agentproto.BitLockerChangeResult) string) string {
	switch {
	case p.Target == agentproto.BackupADDS && !pre.DomainJoined:
		return fail(codeNotJoined, "This computer is not a member of a domain, so there is no AD DS to back up to. Nothing was changed.")
	case p.Target == agentproto.BackupEntra && !pre.EntraJoined:
		return fail(codeNotJoined, "This computer is not joined to Entra ID, so there is nothing to back up to. Nothing was changed.")
	case len(vol.Protectors) == 0:
		return fail(codeNoRecovery, "This volume has no recovery password to back up. Add one first. Nothing was changed.")
	}
	n := 0
	for _, id := range vol.Protectors {
		var err error
		if p.Target == agentproto.BackupADDS {
			err = a.Manager.BackupToAD(ctx, vol.ID, id)
		} else {
			err = a.Manager.BackupToEntra(ctx, vol.Mount, id)
		}
		if err != nil {
			a.Log.Warn("backing a recovery password up failed", "error", err, "target", p.Target)
			return fail(codeBackupFailed, "A recovery password could not be backed up. Check that the computer can reach the directory, and that its policy allows the backup.")
		}
		n++
	}
	return ok("backed_up", agentproto.BitLockerChangeResult{Count: n})
}

// recovery adds a recovery password, escrowed and verified. Mode "replace"
// then removes the ones the volume had: only now that the new one is verified.
func (a *Agent) recovery(ctx context.Context, p agentproto.BitLockerChangeParams, vol *VolumeInfo, fail func(code, msg string) string, ok func(string, agentproto.BitLockerChangeResult) string) string {
	key, pub := a.currentKey()
	if key == nil {
		return fail(codeNotReady, "The agent has no escrow key from the server that is current, so no recovery password can be escrowed. Nothing was changed.")
	}
	old := slices.Clone(vol.Protectors)
	pid, code, msg := a.addEscrowedPassword(ctx, key, pub, vol.ID, "Nothing else was changed.")
	if code != "" {
		return fail(code, msg)
	}
	if p.Mode == agentproto.RecoveryAdd {
		a.forceReport()
		return ok("added", agentproto.BitLockerChangeResult{Escrow: agentproto.EscrowVerified})
	}
	a.removeOld(ctx, vol.ID, old, pid)
	a.forceReport()
	return ok("replaced", agentproto.BitLockerChangeResult{Escrow: agentproto.EscrowVerified, Count: len(old)})
}
