package posture

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/rollup"
)

// The account and firmware controls (ADR-0082, slices P2 and P3 left them for an agent that collects the facts). They
// read the security facts the agent puts in its inventory (agentproto.SecurityFacts): the agent reads, the server
// judges. A computer whose agent sends none has none of these controls, as a computer with no Defender snapshot has no
// Defender control.
const (
	SecureBootControl      = "secure-boot"
	TPMControl             = "tpm"
	PrivilegedAccounts     = "privileged-accounts"
	AccountSettingsControl = "account-settings"
	InactiveAccounts       = "inactive-accounts"
)

// The thresholds of the privileged accounts control. A Linux computer may have this many accounts that can use sudo
// before it is partly; a Windows computer this many enabled local administrators before it is partly, and more than
// WindowsAdminsMax before it is not in place. They are the defaults; the control's weight is the only setting an
// organization's posture policy changes (policy.go).
const (
	LinuxSudoMax      = 5
	WindowsAdminsPart = 3
	WindowsAdminsMax  = 6
)

// securityWeights are the weights of the five controls.
var securityWeights = map[string]int{SecureBootControl: 2, TPMControl: 1, PrivilegedAccounts: 2, AccountSettingsControl: 2, InactiveAccounts: 1}

func init() {
	for k, v := range securityWeights {
		weights[k] = v
	}
}

// names lists up to five of a list's names for a sentence.
func names(l []string) string {
	if len(l) > 5 {
		return strings.Join(l[:5], ", ") + fmt.Sprintf(" and %d more", len(l)-5)
	}
	return strings.Join(l, ", ")
}

// securityItems reads the security facts of a computer as controls. platform is linux or windows; virtualization is
// the inventory's word for a virtual machine or container (empty on hardware); taken is when the inventory arrived.
func securityItems(raw []byte, platform, virtualization string, taken time.Time) []rollup.Item {
	var f agentproto.SecurityFacts
	if len(raw) == 0 || json.Unmarshal(raw, &f) != nil {
		return nil
	}
	item := func(id, state, detail string) rollup.Item {
		return rollup.Item{ID: id, Label: Label(id), Weight: weights[id], Result: rollup.Result{State: state, CheckedAt: taken}, Detail: detail}
	}
	var out []rollup.Item
	// A container has its host's firmware, which says nothing about it, so neither firmware control applies there.
	if virtualization != "container" {
		out = append(out, secureBootItem(f.SecureBoot, item))
		out = append(out, tpmItem(f.TPM, virtualization != "", item))
	}
	if !f.AccountsRead {
		unread := "The computer did not report its accounts."
		out = append(out, item(PrivilegedAccounts, compliance.StateUnknown, unread), item(AccountSettingsControl, compliance.StateUnknown, unread))
		if platform == "windows" {
			out = append(out, item(InactiveAccounts, compliance.StateUnknown, unread))
		}
		return out
	}
	st, detail := privilegedState(platform, f.Privileged)
	out = append(out, item(PrivilegedAccounts, st, detail))
	if len(f.Insecure) > 0 {
		n := make([]string, len(f.Insecure))
		for i, a := range f.Insecure {
			n[i] = a.Name
		}
		out = append(out, item(AccountSettingsControl, compliance.StateNotInPlace, "Accounts that can sign in without a password: "+names(n)+"."))
	} else {
		out = append(out, item(AccountSettingsControl, compliance.StateInPlace, ""))
	}
	if platform == "windows" {
		if len(f.Inactive) > 0 {
			out = append(out, item(InactiveAccounts, compliance.StatePartly,
				fmt.Sprintf("Enabled accounts with no sign-in for %d days: %s.", agentproto.InactiveDays, names(f.Inactive))))
		} else {
			out = append(out, item(InactiveAccounts, compliance.StateInPlace, ""))
		}
	}
	return out
}

func secureBootItem(word string, item func(id, state, detail string) rollup.Item) rollup.Item {
	switch word {
	case agentproto.SecureBootOn:
		return item(SecureBootControl, compliance.StateInPlace, "")
	case agentproto.SecureBootOff:
		return item(SecureBootControl, compliance.StateNotInPlace, "Secure Boot is off.")
	case agentproto.SecureBootUnsupported:
		return item(SecureBootControl, compliance.StateNotApplicable, "The computer did not start through UEFI, so it has no Secure Boot.")
	}
	return item(SecureBootControl, compliance.StateUnknown, "The computer did not report Secure Boot.")
}

func tpmItem(t *agentproto.TPMFacts, virtual bool, item func(id, state, detail string) rollup.Item) rollup.Item {
	switch {
	case t == nil:
		return item(TPMControl, compliance.StateUnknown, "The computer did not report its TPM.")
	case t.Present && t.Version == "1.2":
		return item(TPMControl, compliance.StatePartly, "The TPM is version 1.2; version 2.0 is current.")
	case t.Present:
		return item(TPMControl, compliance.StateInPlace, "")
	case virtual:
		return item(TPMControl, compliance.StateNotApplicable, "A virtual machine with no virtual TPM; the hypervisor adds one.")
	}
	return item(TPMControl, compliance.StateNotInPlace, "The computer has no TPM.")
}

// privilegedState judges the privileged accounts: on Linux, no user id 0 besides root and no more than LinuxSudoMax
// accounts that can sign in and use sudo; on Windows, no more than WindowsAdminsPart enabled administrators, and not in
// place above WindowsAdminsMax.
func privilegedState(platform string, list []agentproto.PrivilegedAccount) (state, detail string) {
	var uid0, enabled []string
	for _, p := range list {
		if p.Why == agentproto.PrivilegedUID0 {
			uid0 = append(uid0, p.Name)
		}
		if p.Enabled && p.Why != agentproto.PrivilegedUID0 {
			enabled = append(enabled, p.Name)
		}
	}
	if len(uid0) > 0 {
		return compliance.StateNotInPlace, "Accounts with user id 0 besides root: " + names(uid0) + "."
	}
	if platform == "windows" {
		switch n := len(enabled); {
		case n > WindowsAdminsMax:
			return compliance.StateNotInPlace, fmt.Sprintf("%d enabled local administrators: %s.", n, names(enabled))
		case n > WindowsAdminsPart:
			return compliance.StatePartly, fmt.Sprintf("%d enabled local administrators: %s.", n, names(enabled))
		}
		return compliance.StateInPlace, ""
	}
	if n := len(enabled); n > LinuxSudoMax {
		return compliance.StatePartly, fmt.Sprintf("%d accounts can use sudo: %s.", n, names(enabled))
	}
	return compliance.StateInPlace, ""
}
