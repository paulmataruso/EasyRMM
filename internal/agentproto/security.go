package agentproto

// SecurityFacts are the facts about a computer's accounts and firmware that its security posture judges (ADR-0082,
// slices P2 and P3 left them for an agent that collects them). The agent reads them and judges nothing: the server
// says what they mean. Every field says "not read" by being empty, never by a guess. The document is added after
// protocol level 2, so an agent sends it only to a server of level 2 or higher.
type SecurityFacts struct {
	// SecureBoot is SecureBootOn, SecureBootOff or SecureBootUnsupported (a BIOS start, with no UEFI Secure Boot to
	// have); empty when the agent could not read it.
	SecureBoot string `json:"secureBoot,omitempty"`
	// TPM is nil when the agent did not look.
	TPM *TPMFacts `json:"tpm,omitempty"`
	// AccountsRead says the account lists below were read. When false they are empty because nothing was read, not
	// because no account matches.
	AccountsRead bool `json:"accountsRead,omitempty"`
	// Privileged are the accounts with administrative power: on Linux, accounts with user id 0 besides root and
	// members of the sudo, wheel and admin groups; on Windows, the members of the local Administrators group.
	Privileged []PrivilegedAccount `json:"privileged,omitempty"`
	// Insecure are accounts that can sign in with a weak setting: no password, or a password never required.
	Insecure []AccountIssue `json:"insecure,omitempty"`
	// Inactive are enabled accounts that have not signed in for InactiveDays or more. Linux does not list them: no
	// portable record of the last sign-in exists there.
	Inactive []string `json:"inactive,omitempty"`
}

// Secure Boot readings.
const (
	SecureBootOn          = "on"
	SecureBootOff         = "off"
	SecureBootUnsupported = "unsupported"
)

// TPMFacts is what the agent read of the computer's TPM.
type TPMFacts struct {
	// Present says a TPM answers. Version is "2.0", "1.2" or empty when it is not known.
	Present bool   `json:"present"`
	Version string `json:"version,omitempty"`
}

// PrivilegedAccount is an account with administrative power.
type PrivilegedAccount struct {
	Name string `json:"name"`
	// Why is "uid0" (a user id 0 besides root), "sudo" (a member of the sudo, wheel or admin group) or
	// "administrators" (a member of the Windows local Administrators group).
	Why     string `json:"why"`
	Enabled bool   `json:"enabled"`
}

// AccountIssue is an account that has an insecure setting.
type AccountIssue struct {
	Name string `json:"name"`
	// Issue is "no_password" (an empty password) or "password_not_required".
	Issue string `json:"issue"`
}

// The sizes of the security facts' lists.
const (
	// MaxSecurityAccounts is the most accounts any list names.
	MaxSecurityAccounts = 64
	// InactiveDays is the days without a sign-in after which an enabled account is listed as inactive.
	InactiveDays = 90
)

// Why a privileged account is listed.
const (
	PrivilegedUID0           = "uid0"
	PrivilegedSudo           = "sudo"
	PrivilegedAdministrators = "administrators"
)

// Issues of an insecure account.
const (
	IssueNoPassword          = "no_password"
	IssuePasswordNotRequired = "password_not_required"
)
