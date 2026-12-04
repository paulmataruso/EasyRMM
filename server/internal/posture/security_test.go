package posture

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/rollup"
)

func states(items []rollup.Item) map[string]string {
	m := map[string]string{}
	for _, it := range items {
		m[it.ID] = it.Result.State
	}
	return m
}

func TestSecurityControlsOfAHealthyLinuxComputer(t *testing.T) {
	raw := `{"secureBoot":"on","tpm":{"present":true,"version":"2.0"},"accountsRead":true,
		"privileged":[{"name":"alice","why":"sudo","enabled":true}]}`
	got := states(securityItems([]byte(raw), "linux", "", time.Now()))
	want := map[string]string{SecureBootControl: "in_place", TPMControl: "in_place", PrivilegedAccounts: "in_place", AccountSettingsControl: "in_place"}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %q, want %q", k, got[k], v)
		}
	}
	if _, ok := got[InactiveAccounts]; ok {
		t.Error("Linux has no inactive accounts control")
	}
}

func TestSecurityControlsFailAndSayWhy(t *testing.T) {
	raw := `{"secureBoot":"off","tpm":{"present":false},"accountsRead":true,
		"privileged":[{"name":"toor","why":"uid0","enabled":true},{"name":"alice","why":"sudo","enabled":true}],
		"insecure":[{"name":"guest","issue":"no_password"}]}`
	items := securityItems([]byte(raw), "linux", "", time.Now())
	got := states(items)
	for _, id := range []string{SecureBootControl, TPMControl, PrivilegedAccounts, AccountSettingsControl} {
		if got[id] != compliance.StateNotInPlace {
			t.Errorf("%s = %q", id, got[id])
		}
	}
	for _, it := range items {
		if it.ID == PrivilegedAccounts && !strings.Contains(it.Detail, "toor") {
			t.Errorf("the reason does not name the account: %q", it.Detail)
		}
		if it.ID == AccountSettingsControl && !strings.Contains(it.Detail, "guest") {
			t.Errorf("the reason does not name the account: %q", it.Detail)
		}
		if it.Weight < 1 {
			t.Errorf("%s has no weight", it.ID)
		}
	}
}

func TestSecurityControlsOfAVirtualMachineAndAContainer(t *testing.T) {
	raw := `{"secureBoot":"unsupported","tpm":{"present":false},"accountsRead":true}`
	got := states(securityItems([]byte(raw), "linux", "kvm", time.Now()))
	if got[SecureBootControl] != compliance.StateNotApplicable || got[TPMControl] != compliance.StateNotApplicable {
		t.Errorf("a BIOS virtual machine: %v", got)
	}
	got = states(securityItems([]byte(raw), "linux", "container", time.Now()))
	if _, ok := got[SecureBootControl]; ok {
		t.Errorf("a container has the host's firmware: %v", got)
	}
	if got[PrivilegedAccounts] != compliance.StateInPlace {
		t.Errorf("a container still has accounts: %v", got)
	}
}

func TestSecurityControlsNeverPassWhatWasNotRead(t *testing.T) {
	got := states(securityItems([]byte(`{}`), "windows", "", time.Now()))
	for _, id := range []string{SecureBootControl, TPMControl, PrivilegedAccounts, AccountSettingsControl, InactiveAccounts} {
		if got[id] != compliance.StateUnknown {
			t.Errorf("%s = %q for facts that were not read", id, got[id])
		}
	}
	if securityItems(nil, "windows", "", time.Now()) != nil || securityItems([]byte("nonsense"), "windows", "", time.Now()) != nil {
		t.Error("an agent that sends no facts gets no controls")
	}
}

func TestWindowsAdministratorsAndInactiveAccounts(t *testing.T) {
	admins := func(n int) string {
		var b []string
		for i := range n {
			b = append(b, `{"name":"HQ\\a`+string(rune('a'+i))+`","why":"administrators","enabled":true}`)
		}
		return strings.Join(b, ",")
	}
	for n, want := range map[int]string{2: "in_place", 4: "partly", 7: "not_in_place"} {
		raw := `{"accountsRead":true,"privileged":[` + admins(n) + `],"inactive":["old1","old2"]}`
		got := states(securityItems([]byte(raw), "windows", "", time.Now()))
		if got[PrivilegedAccounts] != want {
			t.Errorf("%d administrators = %q, want %q", n, got[PrivilegedAccounts], want)
		}
		if got[InactiveAccounts] != "partly" {
			t.Errorf("inactive accounts = %q", got[InactiveAccounts])
		}
	}
	// A disabled administrator does not count.
	raw := `{"accountsRead":true,"privileged":[{"name":"HQ\\Administrator","why":"administrators","enabled":false}]}`
	if got := states(securityItems([]byte(raw), "windows", "", time.Now())); got[PrivilegedAccounts] != "in_place" || got[InactiveAccounts] != "in_place" {
		t.Errorf("%v", got)
	}
}

func TestTPMOneTwoIsPartly(t *testing.T) {
	got := states(securityItems([]byte(`{"tpm":{"present":true,"version":"1.2"},"accountsRead":true}`), "windows", "", time.Now()))
	if got[TPMControl] != "partly" {
		t.Errorf("TPM 1.2 = %q", got[TPMControl])
	}
}
