package linuxssh

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(New().Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// The catalogue table: each action's tier, permission and what it needs (ADR-0102 section 4.4).
func TestCatalogueTable(t *testing.T) {
	type row struct {
		name             string
		perm             rbac.Permission
		stepUp, confirm  bool
		change, preview  bool
		seals, freshRead bool
	}
	want := []row{
		{ActStatus, rbac.PermDeviceView, false, false, false, false, false, true},
		{ActUsers, rbac.PermDeviceView, false, false, false, false, false, true},
		{ActSessions, rbac.PermDeviceView, false, false, false, false, false, false},
		{ActConfigPreview, rbac.PermDeviceHarden, false, false, false, false, false, false},
		{ActConfigApply, rbac.PermDeviceHarden, true, true, true, true, false, false},
		{ActServiceRestart, rbac.PermDeviceHarden, false, true, false, false, false, false},
		{ActAuthKeyAdd, rbac.PermDeviceHarden, true, true, false, false, false, false},
		{ActAuthKeyRemove, rbac.PermDeviceHarden, false, true, false, false, false, false},
		{ActHostKeyBackup, rbac.PermDeviceHarden, false, false, false, false, true, false},
		{ActHostKeyRegenerate, rbac.PermDeviceHarden, true, true, true, false, true, false},
		{ActHostKeyRestore, rbac.PermDeviceHarden, true, true, true, false, false, false},
		{ActUserKeyGenerate, rbac.PermDeviceHarden, false, true, false, false, true, false},
		{ActUserKeyBackup, rbac.PermDeviceHarden, false, false, false, false, true, false},
		{ActUserKeyRestore, rbac.PermDeviceHarden, true, true, false, false, false, false},
	}
	c := catalog(t)
	for _, w := range want {
		a, ok := c.Lookup(Name(w.name))
		if !ok {
			t.Errorf("%s is not in the catalogue", w.name)
			continue
		}
		if a.Permission != w.perm || a.NeedsStepUp() != w.stepUp || a.NeedsConfirm() != w.confirm ||
			(a.Change != nil) != w.change || (a.Change != nil && a.Change.NeedPreview) != w.preview ||
			a.SealsCredential != w.seals || (a.Freshness > 0) != w.freshRead {
			t.Errorf("%s: permission %s stepUp %v confirm %v change %v seals %v fresh %v", w.name, a.Permission, a.NeedsStepUp(), a.NeedsConfirm(), a.Change != nil, a.SealsCredential, a.Freshness)
		}
		if a.Native != agentproto.NativeLinuxSSH || a.Platform != "linux" || len(a.Requires) != 1 || a.Requires[0] != agentproto.CapNativeLinuxSSH || a.Prepare == nil {
			t.Errorf("%s: not a native Linux action with its capability", w.name)
		}
	}
	if got := len(New().Actions()); got != len(want) {
		t.Errorf("the catalogue has %d actions, the table %d", got, len(want))
	}
}

func TestApplyParameters(t *testing.T) {
	a, _ := catalog(t).Lookup(Name(ActConfigApply))
	ok := `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","ports":"22,2222","maxAuthTries":4,"permitRootLogin":"no","allowUsers":"alice bob@10.0.0.*"}`
	if _, err := a.Validate(json.RawMessage(ok)); err != nil {
		t.Fatalf("a good change: %v", err)
	}
	for name, body := range map[string]string{
		"nothing to change":    `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1"}`,
		"MaxAuthTries too low": `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","maxAuthTries":2}`,
		"LoginGraceTime high":  `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","loginGraceTime":601}`,
		"port 0":               `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","ports":"0"}`,
		"port twice":           `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","ports":"22,22"}`,
		"a read-only setting":  `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","ciphers":"aes128-ctr"}`,
		"empty passwords":      `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","permitEmptyPasswords":"yes"}`,
		"injected server key":  `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","ports":"22","_credentialKey":{}}`,
		"no operation ID":      `{"computer":"web1","ports":"22"}`,
		"a bad listen address": `{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","listenAddress":"10.0.0.1;rm"}`,
	} {
		if _, err := a.Validate(json.RawMessage(body)); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

func TestChangeSpecIsTheSameForPreviewAndApply(t *testing.T) {
	_, _, _, shaA, err := winmod.ChangeSpecOf(json.RawMessage(`{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","computer":"web1","ports":"22","windowSeconds":600,"_action":"config_apply","_credentialKey":{"id":"x"}}`), "computer")
	if err != nil {
		t.Fatal(err)
	}
	_, _, _, shaB, _ := winmod.ChangeSpecOf(json.RawMessage(`{"ports":"22","opId":"11111111-5b7d-4c2e-9a41-0d8e6b7f1a22","_action":"config_preview"}`), "computer")
	if shaA != shaB {
		t.Error("a preview and its apply must carry the same specification")
	}
	_, _, _, shaC, _ := winmod.ChangeSpecOf(json.RawMessage(`{"ports":"2222","opId":"11111111-5b7d-4c2e-9a41-0d8e6b7f1a22"}`), "computer")
	if shaA == shaC {
		t.Error("another specification must have another hash")
	}
}

func TestAuthorizedLines(t *testing.T) {
	const key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl user@host"
	for line, ok := range map[string]bool{
		key:                                    true,
		`from="10.0.0.0/8",restrict ` + key:    true,
		`no-pty,expiry-time="20300101" ` + key: true,
		`command="/bin/true" ` + key:           false,
		`environment="A=b" ` + key:             false,
		`permitopen="a:1" ` + key:              false,
		`tunnel="1" ` + key:                    false,
		key + "\n" + key:                       false,
		"not a key":                            false,
		"ssh-dss AAAAB3NzaC1kc3MAAACBAP== x":   false,
	} {
		if got := CheckAuthorizedLine(line) == ""; got != ok {
			t.Errorf("%q: accepted %v, want %v", line, got, ok)
		}
	}
}

func TestHardeningGuard(t *testing.T) {
	st, _ := json.Marshal(Status{HardeningKeys: []string{"PermitRootLogin", "X11Forwarding"}})
	look := func(string, time.Duration) (json.RawMessage, bool) { return st, true }
	if err := guardHardening(look, map[string]any{"permitRootLogin": "no"}); err == nil {
		t.Error("a setting the hardening module owns was changed")
	}
	if err := guardHardening(look, map[string]any{"maxAuthTries": int64(4)}); err != nil {
		t.Errorf("another setting was refused: %v", err)
	}
	none := func(string, time.Duration) (json.RawMessage, bool) { return nil, false }
	if err := guardHardening(none, map[string]any{"permitRootLogin": "no"}); err != nil {
		t.Errorf("without a status the agent decides: %v", err)
	}
}

func TestKeyBits(t *testing.T) {
	for _, c := range []struct {
		t    string
		bits int64
		ok   bool
	}{{"ed25519", 0, true}, {"ed25519", 256, false}, {"rsa", 3072, true}, {"rsa", 2048, false}, {"ecdsa", 384, true}, {"ecdsa", 300, false}, {"", 0, true}} {
		err := checkKeyBits(map[string]any{"keyType": c.t, "bits": c.bits})
		if (err == nil) != c.ok {
			t.Errorf("%s %d: %v", c.t, c.bits, err)
		}
	}
}

func TestStoredResultsHoldNoSealedBytes(t *testing.T) {
	a, _ := catalog(t).Lookup(Name(ActHostKeyBackup))
	out, err := a.Decode(json.RawMessage(`{"keys":[{"path":"/etc/ssh/ssh_host_ed25519_key","keyType":"ed25519","bits":256,"fingerprint":"x","publicKey":"y","credentialId":"c","keyId":"k","enc":"SEALED1","ct":"SEALED2"}],"summary":"s"}`))
	if err != nil {
		t.Fatal(err)
	}
	if s := string(out); strings.Contains(s, "SEALED") || strings.Contains(s, "\"enc\"") || strings.Contains(s, "\"ct\"") {
		t.Errorf("the stored result keeps sealed bytes: %s", s)
	}
}
