//go:build linux

package sshmgr

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/google/uuid"
	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
)

func mustEd25519(t *testing.T) ed25519.PrivateKey {
	t.Helper()
	_, k, err := ed25519.GenerateKey(rand.Reader)
	must(t, err)
	return k
}

// hostSetup gives the computer an ed25519 host key that its sshd names and
// its fake server serves.
func hostSetup(t *testing.T) (c *computer, path string, oldPEM []byte) {
	t.Helper()
	c = newComputer(t)
	c.giveKey("alice")
	path = filepath.Join(c.ssh, "ssh_host_ed25519_key")
	pem, err := marshalPrivate(mustEd25519(t))
	must(t, err)
	s, err := ssh.ParsePrivateKey(pem)
	must(t, err)
	must(t, os.WriteFile(path, pem, 0o600))
	must(t, os.WriteFile(path+".pub", ssh.MarshalAuthorizedKey(s.PublicKey()), 0o644))
	c.writeMain(c.mainText() + "HostKey " + path + "\n")
	c.hostKey = path
	return c, path, pem
}

type orgKey struct {
	priv []byte
	ck   credKey
}

func newOrgKey(t *testing.T) orgKey {
	t.Helper()
	priv, pub, err := escrowcrypto.GenerateKey()
	must(t, err)
	return orgKey{priv: priv, ck: credKey{ID: uuid.NewString(), Org: uuid.NewString(), PublicKey: base64.StdEncoding.EncodeToString(pub)}}
}

func (o orgKey) open(t *testing.T, s SealedKey) []byte {
	t.Helper()
	enc, err := base64.StdEncoding.DecodeString(s.Enc)
	must(t, err)
	ct, err := base64.StdEncoding.DecodeString(s.CT)
	must(t, err)
	ctx := escrowcrypto.Context{Org: o.ck.Org, Device: "credential", Volume: s.CredentialID, Protector: "secret", OrgKey: s.KeyID}
	b, err := escrowcrypto.OpenRaw(o.priv, ctx.Info(), enc, ct)
	must(t, err)
	return b
}

func regenParams(op, path string, o *orgKey) string {
	p := map[string]any{"action": "hostkey_regenerate", "opId": op, "path": path, "windowSeconds": 60}
	if o != nil {
		p["_credentialKey"] = o.ck
	}
	b, _ := json.Marshal(p)
	return string(b)
}

func TestRegenerateSealsBothKeysAndIsReverted(t *testing.T) {
	c, path, oldPEM := hostSetup(t)
	org := newOrgKey(t)
	ok, data, ec, line := c.call(regenParams(op1, path, &org))
	if !ok {
		t.Fatalf("regenerate: %s %s", ec, line)
	}
	var res struct {
		State       string
		Fingerprint string
		Previous    string `json:"previousFingerprint"`
		Sealed      []SealedKey
	}
	_ = json.Unmarshal(data, &res)
	if res.State != "armed" || len(res.Sealed) != 2 || res.Sealed[0].Role != "previous" || res.Sealed[1].Role != "new" {
		t.Fatalf("result: %s", data)
	}
	// Nothing in the result is a private key; both seals open with the org's key and nothing else.
	if strings.Contains(line, "PRIVATE KEY") || strings.Contains(line, strings.Split(strings.TrimSpace(string(oldPEM)), "\n")[1]) {
		t.Error("a private key in the result")
	}
	if got := org.open(t, res.Sealed[0]); string(got) != string(oldPEM) {
		t.Error("the sealed old key is not the old key")
	}
	newPriv := org.open(t, res.Sealed[1])
	disk, _ := os.ReadFile(path)
	if string(newPriv) != string(disk) || string(disk) == string(oldPEM) {
		t.Error("the sealed new key is not the key on disk")
	}
	s, err := ssh.ParsePrivateKey(disk)
	must(t, err)
	if ssh.FingerprintSHA256(s.PublicKey()) != res.Fingerprint || res.Fingerprint == res.Previous {
		t.Error("fingerprints")
	}
	if st, _ := os.Stat(path); st.Mode().Perm() != 0o600 {
		t.Errorf("mode %v", st.Mode().Perm())
	}
	pub, _ := os.ReadFile(path + ".pub")
	if pk, _, _, _, err := ssh.ParseAuthorizedKey(pub); err != nil || ssh.FingerprintSHA256(pk) != res.Fingerprint {
		t.Error("the public file does not match")
	}
	other := newOrgKey(t)
	func() {
		defer func() { _ = recover() }()
		enc, _ := base64.StdEncoding.DecodeString(res.Sealed[1].Enc)
		ct, _ := base64.StdEncoding.DecodeString(res.Sealed[1].CT)
		ctx := escrowcrypto.Context{Org: other.ck.Org, Device: "credential", Volume: res.Sealed[1].CredentialID, Protector: "secret", OrgKey: res.Sealed[1].KeyID}
		if _, err := escrowcrypto.OpenRaw(other.priv, ctx.Info(), enc, ct); err == nil {
			t.Error("another key opened the seal")
		}
	}()

	// Not kept: the old key comes back, byte for byte, with its public half.
	oldPub := ssh.MarshalAuthorizedKey(mustPub(t, oldPEM))
	if out, code := c.rt.Fire(op1); code != 0 {
		t.Fatalf("revert: %s", out)
	}
	if b, _ := os.ReadFile(path); string(b) != string(oldPEM) {
		t.Error("the old key is not back")
	}
	if b, _ := os.ReadFile(path + ".pub"); string(b) != string(oldPub) {
		t.Error("the old public key is not back")
	}
}

func mustPub(t *testing.T, pem []byte) ssh.PublicKey {
	t.Helper()
	s, err := ssh.ParsePrivateKey(pem)
	must(t, err)
	return s.PublicKey()
}

func TestRegenerateKeptStays(t *testing.T) {
	c, path, oldPEM := hostSetup(t)
	org := newOrgKey(t)
	if ok, _, ec, _ := c.call(regenParams(op1, path, &org)); !ok {
		t.Fatal(ec)
	}
	if ok, d, ec, _ := c.call(`{"action":"change_keep","opId":"` + op1 + `"}`); !ok || !strings.Contains(string(d), "kept") {
		t.Fatalf("keep: %s %s", d, ec)
	}
	_, _ = c.rt.Fire(op1)
	if b, _ := os.ReadFile(path); string(b) == string(oldPEM) {
		t.Error("a kept key was reverted")
	}
}

func TestRegenerateRefusals(t *testing.T) {
	c, path, oldPEM := hostSetup(t)
	org := newOrgKey(t)
	before := tree(t, c.ssh)
	cases := []struct{ name, params, code string }{
		{"no keystore key", regenParams(op1, path, nil), "keystore_unavailable"},
		{"not a host key", regenParams(op1, filepath.Join(c.ssh, "sshd_config"), &org), "not_a_host_key"},
		{"relative", regenParams(op1, "ssh_host_ed25519_key", &org), "bad_params"},
		{"bad op", regenParams("zz", path, &org), "bad_params"},
		{"private key param", `{"action":"hostkey_regenerate","opId":"` + op1 + `","path":"` + path + `","privateKey":"x","_credentialKey":` + mustJSON(org.ck) + `}`, "bad_params"},
		{"broken key", strings.Replace(regenParams(op1, path, &org), org.ck.PublicKey, "AAAA", 1), "keystore_unavailable"},
	}
	for _, tc := range cases {
		if ok, _, ec, _ := c.call(tc.params); ok || ec != tc.code {
			t.Errorf("%s: %v %s, want %s", tc.name, ok, ec, tc.code)
		}
	}
	if tree(t, c.ssh) != before || OpenChange(c.e) != nil {
		t.Error("a refused regeneration changed something")
	}
	// A symlinked key file is refused.
	real := filepath.Join(c.etc, "real_key")
	must(t, os.Rename(path, real))
	must(t, os.Symlink(real, path))
	if ok, _, ec, _ := c.call(regenParams(op1, path, &org)); ok || ec != "key_unreadable" {
		t.Errorf("symlink: %v %s", ok, ec)
	}
	must(t, os.Remove(path))
	must(t, os.Rename(real, path))
	// A key with a passphrase is refused, without its text.
	blk, err := ssh.MarshalPrivateKeyWithPassphrase(mustEd25519(t), "", []byte("pw"))
	must(t, err)
	enc := pem.EncodeToMemory(blk)
	must(t, os.WriteFile(path, enc, 0o600))
	if ok, _, ec, _ := c.call(regenParams(op1, path, &org)); ok || ec != "key_encrypted" {
		t.Errorf("passphrase: %v %s", ok, ec)
	}
	must(t, os.WriteFile(path, oldPEM, 0o600))
	// An open change of another module blocks it, before anything is made.
	_, _ = c.rt.Run(`rv_arm ` + op2 + ` firewall 60 sshd ` + c.rt.Write("x", "x"))
	if ok, _, ec, _ := c.call(regenParams(op1, path, &org)); ok || ec != "revert_pending" {
		t.Errorf("open change: %v %s", ok, ec)
	}
}

func TestRegenerateRevertsWhenSshdDoesNotServeTheNewKey(t *testing.T) {
	c, path, oldPEM := hostSetup(t)
	org := newOrgKey(t)
	// The fake server keeps serving a different key: sshd did not read the new file.
	stale := filepath.Join(c.etc, "stale_key")
	must(t, os.WriteFile(stale, func() []byte { b, _ := marshalPrivate(mustEd25519(t)); return b }(), 0o600))
	c.hostKey = stale
	ok, _, ec, line := c.call(regenParams(op1, path, &org))
	if ok || ec != "probe_failed" {
		t.Fatalf("%v %s %s", ok, ec, line)
	}
	if b, _ := os.ReadFile(path); string(b) != string(oldPEM) || state(c, op1) != "reverted" {
		t.Errorf("not reverted: %s", state(c, op1))
	}
	// And with no connection at all.
	c.hostKey = path
	c.dialFail = true
	if ok, _, ec, _ := c.call(regenParams(op2, path, &org)); ok || ec != "probe_failed" {
		t.Errorf("no connection: %v %s", ok, ec)
	}
	if b, _ := os.ReadFile(path); string(b) != string(oldPEM) {
		t.Error("not restored")
	}
}

func restoreParams(op, path, fp, key string) string {
	b, _ := json.Marshal(map[string]any{"action": "hostkey_restore", "opId": op, "path": path, "fingerprint": fp, "privateKey": key, "windowSeconds": 60})
	return string(b)
}

func TestRestoreChecksTheFingerprintAndNeverEchoesTheKey(t *testing.T) {
	c, path, oldPEM := hostSetup(t)
	backup, err := marshalPrivate(mustEd25519(t))
	must(t, err)
	fp := ssh.FingerprintSHA256(mustPub(t, backup))
	body := strings.Split(strings.TrimSpace(string(backup)), "\n")[1]

	// A different fingerprint: refused, nothing armed, nothing changed.
	before := tree(t, c.ssh)
	ok, _, ec, line := c.call(restoreParams(op1, path, "SHA256:other", string(backup)))
	if ok || ec != "fingerprint_mismatch" || strings.Contains(line, body) {
		t.Errorf("mismatch: %v %s", ok, ec)
	}
	if tree(t, c.ssh) != before || OpenChange(c.e) != nil {
		t.Error("a refused restore changed something")
	}
	// Not a key.
	if ok, _, ec, line := c.call(restoreParams(op1, path, fp, "hello")); ok || ec != "bad_key" || strings.Contains(line, "hello") {
		t.Errorf("not a key: %v %s", ok, ec)
	}
	// A failure after the arming does not echo the key either.
	c.dialFail = true
	ok, _, ec, line = c.call(restoreParams(op1, path, fp, string(backup)))
	if ok || ec != "probe_failed" || strings.Contains(line, body) || strings.Contains(line, "PRIVATE") {
		t.Errorf("probe: %v %s %s", ok, ec, line)
	}
	if b, _ := os.ReadFile(path); string(b) != string(oldPEM) {
		t.Error("not restored after a failed probe")
	}

	// The right key goes in behind the change, is served, and is reverted if not kept.
	c.dialFail = false
	ok, data, ec, line := c.call(restoreParams(op2, path, fp, string(backup)))
	if !ok || strings.Contains(line, body) || strings.Contains(line, "PRIVATE") {
		t.Fatalf("restore: %s %s", ec, line)
	}
	var res struct{ State, Fingerprint string }
	_ = json.Unmarshal(data, &res)
	if res.State != "armed" || res.Fingerprint != fp {
		t.Errorf("result: %s", data)
	}
	if b, _ := os.ReadFile(path); string(b) != string(backup) {
		t.Error("the key is not in place")
	}
	if st, _ := os.Stat(path); st.Mode().Perm() != 0o600 {
		t.Errorf("mode %v", st.Mode().Perm())
	}
	if out, code := c.rt.Fire(op2); code != 0 {
		t.Fatal(out)
	}
	if b, _ := os.ReadFile(path); string(b) != string(oldPEM) {
		t.Error("the old key is not back")
	}
	// Restoring the key that is already there changes nothing.
	ok, data, _, _ = c.call(restoreParams("55555555-5555-4555-8555-555555555555", path, ssh.FingerprintSHA256(mustPub(t, oldPEM)), string(oldPEM)))
	if !ok || !strings.Contains(string(data), "unchanged") || OpenChange(c.e) != nil {
		t.Errorf("same key: %s", data)
	}
}

func TestRestoreOnARebuiltServerWithNoKeyFile(t *testing.T) {
	c, path, _ := hostSetup(t)
	must(t, os.Remove(path))
	must(t, os.Remove(path+".pub"))
	backup, _ := marshalPrivate(mustEd25519(t))
	fp := ssh.FingerprintSHA256(mustPub(t, backup))
	c.hostKey = path
	ok, _, ec, _ := c.call(restoreParams(op1, path, fp, string(backup)))
	if !ok {
		t.Fatal(ec)
	}
	if st, err := os.Stat(path); err != nil || st.Mode().Perm() != 0o600 {
		t.Errorf("new key file: %v", err)
	}
	_, _ = c.rt.Fire(op1)
	if _, err := os.Stat(path); err == nil {
		t.Error("a key file that did not exist was left behind")
	}
}

func TestSealingNeedsAUsableKey(t *testing.T) {
	_, err := sealPrivate(nil, "x", "/p", []byte("k"), mustPub(t, func() []byte { b, _ := marshalPrivate(mustEd25519(t)); return b }()))
	if code(err) != "keystore_unavailable" {
		t.Errorf("%v", err)
	}
	for _, ck := range []credKey{
		{ID: "x", Org: uuid.NewString(), PublicKey: "AAAA"},
		{ID: uuid.NewString(), Org: "x", PublicKey: "AAAA"},
		{ID: uuid.NewString(), Org: uuid.NewString(), PublicKey: "!!"},
	} {
		if _, _, _, err := ck.parse(); code(err) != "keystore_unavailable" {
			t.Errorf("%+v: %v", ck, err)
		}
	}
}

func mustJSON(v any) string {
	b, _ := json.Marshal(v)
	return string(b)
}
