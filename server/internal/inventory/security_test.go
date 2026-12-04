package inventory

import (
	"reflect"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestCleanSecurityKeepsOnlyWhatItKnows(t *testing.T) {
	if cleanSecurity(nil) != nil {
		t.Error("an agent that sends none stays nil")
	}
	in := &agentproto.SecurityFacts{
		SecureBoot: "maybe", TPM: &agentproto.TPMFacts{Present: true, Version: "9.9"}, AccountsRead: true,
		Privileged: []agentproto.PrivilegedAccount{{Name: "alice\x00", Why: "sudo", Enabled: true}, {Name: "x", Why: "king"}, {Name: "", Why: "sudo"}},
		Insecure:   []agentproto.AccountIssue{{Name: "guest", Issue: "no_password"}, {Name: "y", Issue: "odd"}},
		Inactive:   []string{" old ", "", strings.Repeat("n", 500)},
	}
	for range 100 {
		in.Inactive = append(in.Inactive, "extra")
	}
	out := cleanSecurity(in)
	if out.SecureBoot != "" || out.TPM == nil || !out.TPM.Present || out.TPM.Version != "" {
		t.Errorf("firmware facts = %q %+v", out.SecureBoot, out.TPM)
	}
	if want := []agentproto.PrivilegedAccount{{Name: "alice", Why: "sudo", Enabled: true}}; !reflect.DeepEqual(out.Privileged, want) {
		t.Errorf("privileged = %+v", out.Privileged)
	}
	if want := []agentproto.AccountIssue{{Name: "guest", Issue: "no_password"}}; !reflect.DeepEqual(out.Insecure, want) {
		t.Errorf("insecure = %+v", out.Insecure)
	}
	if len(out.Inactive) != agentproto.MaxSecurityAccounts || out.Inactive[0] != "old" || len(out.Inactive[1]) != 256 {
		t.Errorf("inactive = %d %q", len(out.Inactive), out.Inactive[0])
	}
}

func TestCleanSecurityDropsAccountsThatWereNotRead(t *testing.T) {
	out := cleanSecurity(&agentproto.SecurityFacts{SecureBoot: "on", Privileged: []agentproto.PrivilegedAccount{{Name: "a", Why: "sudo"}}})
	if out.AccountsRead || out.Privileged != nil || out.SecureBoot != "on" {
		t.Errorf("%+v", out)
	}
}
