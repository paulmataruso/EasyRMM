//go:build !windows

package inventory

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestSecurityFactsOfAUEFIComputerWithATPM(t *testing.T) {
	root := tree(t, map[string]string{
		"etc/passwd":                           testPasswd,
		"etc/shadow":                           testShadow,
		"etc/group":                            testGroup,
		"sys/class/tpm/tpm0/tpm_version_major": "2\n",
		"sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c": "\x06\x00\x00\x00\x01",
	})
	s := Collector{Root: root}.security()
	if s.SecureBoot != "on" || s.TPM == nil || !s.TPM.Present || s.TPM.Version != "2.0" || !s.AccountsRead || len(s.Privileged) != 3 || len(s.Insecure) != 1 {
		t.Errorf("security = %+v", s)
	}
	if s.Inactive != nil {
		t.Error("Linux lists no inactive accounts")
	}
}

func TestSecurityFactsOfABIOSComputerWithNoTPMAndNoShadow(t *testing.T) {
	root := tree(t, map[string]string{"etc/passwd": testPasswd, "etc/group": testGroup})
	s := Collector{Root: root}.security()
	if s.SecureBoot != "unsupported" || !reflect.DeepEqual(s.TPM, &agentproto.TPMFacts{}) {
		t.Errorf("firmware facts = %q %+v", s.SecureBoot, s.TPM)
	}
	if s.AccountsRead || len(s.Privileged) != 0 {
		t.Errorf("accounts were marked read without /etc/shadow: %+v", s)
	}
}

func TestSecureBootOffAndAnUnreadableVariable(t *testing.T) {
	name := "sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"
	root := tree(t, map[string]string{name: "\x06\x00\x00\x00\x00"})
	if got := (Collector{Root: root}).secureBoot(); got != "off" {
		t.Errorf("off = %q", got)
	}
	if err := os.Remove(filepath.Join(root, name)); err != nil {
		t.Fatal(err)
	}
	if got := (Collector{Root: root}).secureBoot(); got != "" {
		t.Errorf("a variable that is not there on a UEFI computer = %q", got)
	}
}

func TestContainersLeaveFirmwareFactsUnread(t *testing.T) {
	root := tree(t, map[string]string{"run/systemd/container": "docker\n", "etc/passwd": testPasswd, "etc/group": testGroup, "etc/shadow": testShadow})
	s := Collector{Root: root}.security()
	if s.SecureBoot != "" || s.TPM != nil || !s.AccountsRead {
		t.Errorf("security in a container = %+v", s)
	}
}
