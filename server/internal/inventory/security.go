package inventory

import (
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// cleanSecurity keeps the security facts an agent reported (ADR-0082) in the forms the posture reads: a known Secure
// Boot word, a known TPM version, and bounded lists of named accounts with known reasons. A fact it does not know is
// dropped, never guessed, so a newer agent's extra words read as not reported. nil, from an agent that does not look,
// stays nil.
func cleanSecurity(in *agentproto.SecurityFacts) *agentproto.SecurityFacts {
	if in == nil {
		return nil
	}
	out := &agentproto.SecurityFacts{AccountsRead: in.AccountsRead}
	switch in.SecureBoot {
	case agentproto.SecureBootOn, agentproto.SecureBootOff, agentproto.SecureBootUnsupported:
		out.SecureBoot = in.SecureBoot
	}
	if in.TPM != nil {
		out.TPM = &agentproto.TPMFacts{Present: in.TPM.Present}
		if in.TPM.Present {
			switch in.TPM.Version {
			case "1.2", "2.0":
				out.TPM.Version = in.TPM.Version
			}
		}
	}
	if !in.AccountsRead {
		return out
	}
	for _, p := range in.Privileged {
		name := text(p.Name, 256)
		if name == "" || len(out.Privileged) >= agentproto.MaxSecurityAccounts {
			continue
		}
		switch p.Why {
		case agentproto.PrivilegedUID0, agentproto.PrivilegedSudo, agentproto.PrivilegedAdministrators:
			out.Privileged = append(out.Privileged, agentproto.PrivilegedAccount{Name: name, Why: p.Why, Enabled: p.Enabled})
		}
	}
	for _, a := range in.Insecure {
		name := text(a.Name, 256)
		if name == "" || len(out.Insecure) >= agentproto.MaxSecurityAccounts {
			continue
		}
		switch a.Issue {
		case agentproto.IssueNoPassword, agentproto.IssuePasswordNotRequired:
			out.Insecure = append(out.Insecure, agentproto.AccountIssue{Name: name, Issue: a.Issue})
		}
	}
	for _, n := range in.Inactive {
		if n = strings.TrimSpace(text(n, 256)); n != "" && len(out.Inactive) < agentproto.MaxSecurityAccounts {
			out.Inactive = append(out.Inactive, n)
		}
	}
	return out
}
