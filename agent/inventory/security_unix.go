//go:build !windows

package inventory

import (
	"os"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// efiSecureBootVar is the EFI variable that holds the Secure Boot state; its last byte is 1 when Secure Boot is on.
const efiSecureBootVar = "/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"

// security reads the facts the security posture judges (ADR-0082): Secure Boot, the TPM, and the privileged and insecure
// accounts. It judges nothing. A file it cannot read leaves its fact empty.
func (c Collector) security() *agentproto.SecurityFacts {
	s := &agentproto.SecurityFacts{}
	// A container has the host's firmware, not its own: the firmware facts are left unread there.
	if c.virtualization(c.system()) != "container" {
		s.SecureBoot, s.TPM = c.secureBoot(), c.tpm()
	}
	passwd, perr := os.ReadFile(c.path("/etc/passwd"))
	group, gerr := os.ReadFile(c.path("/etc/group"))
	if perr != nil || gerr != nil {
		return s
	}
	// /etc/shadow needs root; the agent runs as root, but a copy it cannot read leaves the insecure list unread, and
	// then the accounts are not marked as read.
	shadow, serr := os.ReadFile(c.path("/etc/shadow"))
	if serr != nil {
		return s
	}
	s.AccountsRead = true
	s.Privileged, s.Insecure = linuxAccounts(string(passwd), string(shadow), string(group))
	return s
}

// secureBoot reads the EFI variable. A computer that did not start through EFI has no Secure Boot to have.
func (c Collector) secureBoot() string {
	if _, err := os.Stat(c.path("/sys/firmware/efi")); err != nil {
		return agentproto.SecureBootUnsupported
	}
	b, err := os.ReadFile(c.path(efiSecureBootVar))
	if err != nil || len(b) == 0 {
		return ""
	}
	if b[len(b)-1] == 1 {
		return agentproto.SecureBootOn
	}
	return agentproto.SecureBootOff
}

// tpm looks for the kernel's TPM device; its version is in sysfs for a TPM 2.0 and a 1.2. The kernel registers no
// TPM class without a TPM, so a missing directory says there is none.
func (c Collector) tpm() *agentproto.TPMFacts {
	if _, err := os.Stat(c.path("/sys/class/tpm/tpm0")); err != nil {
		return &agentproto.TPMFacts{}
	}
	t := &agentproto.TPMFacts{Present: true}
	switch c.read("/sys/class/tpm/tpm0/tpm_version_major") {
	case "2":
		t.Version = "2.0"
	case "1":
		t.Version = "1.2"
	}
	return t
}
