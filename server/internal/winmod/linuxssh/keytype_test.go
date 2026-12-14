package linuxssh

import (
	"encoding/json"
	"errors"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

// An agent before rc.40 sent the SSH wire name of a key's type; the server keeps and shows the short name.
func TestNormalizeKeyType(t *testing.T) {
	for in, want := range map[string]string{
		"ed25519": "ed25519", "ecdsa": "ecdsa", "rsa": "rsa",
		"ssh-ed25519": "ed25519", "ecdsa-sha2-nistp256": "ecdsa", "ecdsa-sha2-nistp384": "ecdsa", "ecdsa-sha2-nistp521": "ecdsa",
		"ssh-rsa": "rsa", "rsa-sha2-256": "rsa", "rsa-sha2-512": "rsa",
	} {
		if got := NormalizeKeyType(in); got != want || !validKeyType(got) {
			t.Errorf("%q: %q", in, got)
		}
	}
	for _, in := range []string{"", "ssh-dss", "ecdsa-sha2-nistp999", "sk-ssh-ed25519@openssh.com", "ED25519", "dsa"} {
		if validKeyType(NormalizeKeyType(in)) {
			t.Errorf("%q was let in", in)
		}
	}
}

// The agent's real sealed keys pass the check with the short name and with the older agent's wire name; a type that is
// none of them is refused as a *jobs.RefusedError, which ends the run instead of failing the recording.
func TestCheckSealedTypeForms(t *testing.T) {
	var res struct {
		User   string      `json:"user"`
		Sealed []SealedKey `json:"sealed"`
	}
	if err := json.Unmarshal(fixture(t, ActUserKeyGenerate), &res); err != nil {
		t.Fatal(err)
	}
	k := res.Sealed[0]
	k.LinuxUser = res.User
	for _, ty := range []string{k.KeyType, "ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa", "rsa-sha2-512"} {
		k.KeyType = ty
		if _, _, _, err := checkSealed(k, "user"); err != nil {
			t.Errorf("%q: %v", ty, err)
		}
	}
	k.KeyType = "ssh-dss"
	_, _, _, err := checkSealed(k, "user")
	var refused *jobs.RefusedError
	if !errors.As(err, &refused) {
		t.Errorf("a bad type: %v", err)
	}
}
