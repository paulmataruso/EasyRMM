//go:build linux

package sshmgr

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
)

const (
	testOrg = "11111111-1111-4111-8111-111111111111"
	testKey = "22222222-2222-4222-8222-222222222222"
)

type orgKey struct {
	priv []byte
	json string
}

func newOrgKey(t *testing.T) orgKey {
	t.Helper()
	priv, pub, err := escrowcrypto.GenerateKey()
	if err != nil {
		t.Fatal(err)
	}
	return orgKey{priv, fmt.Sprintf(`{"id":%q,"org":%q,"publicKey":%q}`, testKey, testOrg, base64.StdEncoding.EncodeToString(pub))}
}

type sealedRow struct {
	Path, KeyType, Fingerprint, PublicKey, CredentialID, KeyID, Enc, CT string
}

func (k orgKey) open(t *testing.T, s sealedRow, org, key string) ([]byte, error) {
	t.Helper()
	enc, _ := base64.StdEncoding.DecodeString(s.Enc)
	ct, _ := base64.StdEncoding.DecodeString(s.CT)
	return escrowcrypto.OpenRaw(k.priv, sealContext(org, s.CredentialID, key).Info(), enc, ct)
}

func sealedOf(t *testing.T, data json.RawMessage) []sealedRow {
	t.Helper()
	var r struct{ Sealed []sealedRow }
	if err := json.Unmarshal(data, &r); err != nil {
		t.Fatal(err)
	}
	return r.Sealed
}

func TestUserkeyGenerateEveryTypeAndModes(t *testing.T) {
	ok1 := newOrgKey(t)
	for _, c := range []struct{ typ, file string }{{"", "id_ed25519"}, {"ed25519", "id_ed25519"}, {"ecdsa", "id_ecdsa"}, {"rsa", "id_rsa"}} {
		f := newFixture(t)
		f.env.SELinux = func() bool { return true }
		ok, data, ec := f.call(`{"action":"userkey_generate","user":"alice","type":"` + c.typ + `","_credentialKey":` + ok1.json + `}`)
		if !ok {
			t.Fatalf("%s: %s", c.typ, ec)
		}
		if strings.Contains(string(data), "PRIVATE KEY") {
			t.Fatalf("%s: a private key is in the result", c.typ)
		}
		priv := filepath.Join(f.home, ".ssh", c.file)
		st, err := os.Stat(priv)
		if err != nil || st.Mode().Perm() != 0o600 {
			t.Fatalf("%s: private file mode: %v %v", c.typ, st, err)
		}
		if sys := st.Sys().(*syscall.Stat_t); int(sys.Uid) != uid() || int(sys.Gid) != os.Getegid() {
			t.Errorf("owner of the private key: %d:%d", sys.Uid, sys.Gid)
		}
		pst, err := os.Stat(priv + ".pub")
		if err != nil || pst.Mode().Perm() != 0o644 {
			t.Errorf("%s: public file mode: %v %v", c.typ, pst, err)
		}
		if d, _ := os.Stat(filepath.Join(f.home, ".ssh")); d.Mode().Perm() != 0o700 {
			t.Errorf(".ssh mode %v", d.Mode().Perm())
		}
		// The label is restored on SELinux.
		if !strings.Contains(strings.Join(f.cmds, "\n"), "restorecon -F "+filepath.Join(f.home, ".ssh")) {
			t.Errorf("restorecon was not run: %v", f.cmds)
		}
		// The sealed copy opens with the right key and context only, and is
		// the file's content.
		rows := sealedOf(t, data)
		if len(rows) != 1 {
			t.Fatalf("sealed rows: %d", len(rows))
		}
		onDisk, _ := os.ReadFile(priv)
		got, err := ok1.open(t, rows[0], testOrg, testKey)
		if err != nil || string(got) != string(onDisk) {
			t.Fatalf("%s: sealed copy does not open to the file: %v", c.typ, err)
		}
		if _, err := ok1.open(t, rows[0], "33333333-3333-4333-8333-333333333333", testKey); err == nil {
			t.Error("opened under another organization")
		}
		if _, err := ok1.open(t, rows[0], testOrg, "44444444-4444-4444-8444-444444444444"); err == nil {
			t.Error("opened under another key id")
		}
		other := newOrgKey(t)
		if _, err := other.open(t, rows[0], testOrg, testKey); err == nil {
			t.Error("opened with another private key")
		}
		pk, _ := ssh.ParsePrivateKey(onDisk)
		if rows[0].Fingerprint != ssh.FingerprintSHA256(pk.PublicKey()) {
			t.Error("fingerprint of the sealed row differs from the key")
		}
	}
}

func TestUserkeyGenerateRefusals(t *testing.T) {
	k := newOrgKey(t)
	f := newFixture(t)
	if ok, _, c := f.call(`{"action":"userkey_generate","user":"alice"}`); ok || c != "keystore_required" {
		t.Errorf("no sealing key: %s", c)
	}
	if _, err := os.Stat(filepath.Join(f.home, ".ssh", "id_ed25519")); err == nil {
		t.Error("a key was written although it could not be backed up")
	}
	if ok, _, c := f.call(`{"action":"userkey_generate","user":"alice","backup":false}`); !ok {
		t.Fatalf("no backup asked: %s", c)
	}
	if ok, _, c := f.call(`{"action":"userkey_generate","user":"alice","backup":false}`); ok || c != "key_exists" {
		t.Errorf("second key: %s", c)
	}
	for _, p := range []string{`"type":"dsa"`, `"type":"rsa","bits":1024`, `"type":"ecdsa","bits":100`} {
		if ok, _, _ := f.call(`{"action":"userkey_generate","user":"alice","backup":false,` + p + `}`); ok {
			t.Errorf("%s accepted", p)
		}
	}
	if ok, _, c := f.call(`{"action":"userkey_generate","user":"svc","backup":false}`); ok || c != "not_a_login_account" {
		t.Errorf("system account: %s", c)
	}
	// A symlinked .ssh is refused.
	f2 := newFixture(t)
	other := tmp(t)
	_ = os.Symlink(other, filepath.Join(f2.home, ".ssh"))
	if ok, _, c := f2.call(`{"action":"userkey_generate","user":"alice","backup":false}`); ok || c != "symlink_refused" {
		t.Errorf("symlinked .ssh: %s", c)
	}
	if ents, _ := os.ReadDir(other); len(ents) != 0 {
		t.Error("wrote through the symlink")
	}
	// A bad sealing key.
	if ok, _, c := f.call(`{"action":"userkey_backup","user":"alice","name":"id_ed25519","_credentialKey":{"id":"x","org":"y","publicKey":"z"}}`); ok || c != "bad_params" {
		t.Errorf("bad sealing key: %s", c)
	}
	_ = k
}

func TestUserkeyBackupAndRestoreRoundTrip(t *testing.T) {
	k := newOrgKey(t)
	f := newFixture(t)
	ok, data, c := f.call(`{"action":"userkey_generate","user":"alice","type":"ecdsa"}`)
	if ok || c != "keystore_required" {
		t.Fatalf("expected keystore_required, got %s", c)
	}
	if ok, _, c = f.call(`{"action":"userkey_generate","user":"alice","type":"ecdsa","backup":false}`); !ok {
		t.Fatal(c)
	}
	priv := filepath.Join(f.home, ".ssh", "id_ecdsa")
	orig, _ := os.ReadFile(priv)
	ok, data, c = f.call(`{"action":"userkey_backup","user":"alice","name":"id_ecdsa","_credentialKey":` + k.json + `}`)
	if !ok {
		t.Fatal(c)
	}
	if strings.Contains(string(data), "PRIVATE KEY") || strings.Contains(string(data), base64.StdEncoding.EncodeToString(orig[:40])) {
		t.Fatal("the private key is in the backup result in the clear")
	}
	rows := sealedOf(t, data)
	secret, err := k.open(t, rows[0], testOrg, testKey)
	if err != nil || string(secret) != string(orig) {
		t.Fatalf("backup does not open to the key: %v", err)
	}
	// Restore on a user that lacks the key, as the cross-computer restore does.
	g := newFixture(t)
	req, _ := json.Marshal(map[string]any{"action": "userkey_restore", "user": "alice", "name": "id_ecdsa", "fingerprint": rows[0].Fingerprint, "secret": string(secret)})
	if ok, data, c = g.call(string(req)); !ok {
		t.Fatalf("restore: %s", c)
	}
	if strings.Contains(string(data), "PRIVATE KEY") {
		t.Error("restore result holds the key")
	}
	got, _ := os.ReadFile(filepath.Join(g.home, ".ssh", "id_ecdsa"))
	if string(got) != string(orig) {
		t.Error("restored file differs")
	}
	if st, _ := os.Stat(filepath.Join(g.home, ".ssh", "id_ecdsa")); st.Mode().Perm() != 0o600 {
		t.Errorf("restored mode %v", st.Mode().Perm())
	}
	if st, err := os.Stat(filepath.Join(g.home, ".ssh", "id_ecdsa.pub")); err != nil || st.Mode().Perm() != 0o644 {
		t.Errorf("restored public file: %v %v", st, err)
	}
	// Restoring again refuses to overwrite.
	if ok, _, c = g.call(string(req)); ok || c != "key_exists" {
		t.Errorf("second restore: %s", c)
	}
	// A mismatched fingerprint writes nothing.
	h := newFixture(t)
	bad, _ := json.Marshal(map[string]any{"action": "userkey_restore", "user": "alice", "name": "id_ecdsa", "fingerprint": "SHA256:nope", "secret": string(secret)})
	if ok, data, c = h.call(string(bad)); ok || c != "fingerprint_mismatch" {
		t.Errorf("mismatch: %s", c)
	}
	if strings.Contains(string(data), "PRIVATE") {
		t.Error("leak on mismatch")
	}
	if _, err := os.Stat(filepath.Join(h.home, ".ssh")); err == nil {
		t.Error("a mismatched restore created files")
	}
	// Garbage as the secret.
	junk, _ := json.Marshal(map[string]any{"action": "userkey_restore", "user": "alice", "name": "id_ecdsa", "fingerprint": rows[0].Fingerprint, "secret": "not a key SECRETWORD"})
	if ok, data, c = h.call(string(junk)); ok || c != "bad_key" || strings.Contains(string(data), "SECRETWORD") {
		t.Errorf("junk: %s", c)
	}
}

func TestUserkeyBackupRefusals(t *testing.T) {
	k := newOrgKey(t)
	f := newFixture(t)
	if ok, _, c := f.call(`{"action":"userkey_backup","user":"alice","name":"id_ed25519","_credentialKey":` + k.json + `}`); ok || (c != "not_found") {
		t.Errorf("no key: %s", c)
	}
	if ok, _, c := f.call(`{"action":"userkey_backup","user":"alice","name":"../x","_credentialKey":` + k.json + `}`); ok || c != "bad_params" {
		t.Errorf("path in name: %s", c)
	}
	if ok, _, c := f.call(`{"action":"userkey_backup","user":"alice","name":"id_ed25519"}`); ok || c != "keystore_required" {
		t.Errorf("no sealing key: %s", c)
	}
	// A key with a passphrase.
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	blk, _ := ssh.MarshalPrivateKeyWithPassphrase(key, "c", []byte("pw"))
	_ = os.MkdirAll(filepath.Join(f.home, ".ssh"), 0o700)
	_ = os.WriteFile(filepath.Join(f.home, ".ssh", "id_ed25519"), pem.EncodeToMemory(blk), 0o600)
	if ok, _, c := f.call(`{"action":"userkey_backup","user":"alice","name":"id_ed25519","_credentialKey":` + k.json + `}`); ok || c != "passphrase_protected" {
		t.Errorf("passphrase: %s", c)
	}
	// An unsafe file.
	_ = os.Chmod(filepath.Join(f.home, ".ssh", "id_ed25519"), 0o666)
	if ok, _, c := f.call(`{"action":"userkey_backup","user":"alice","name":"id_ed25519","_credentialKey":` + k.json + `}`); ok || c != "unsafe_permissions" {
		t.Errorf("world-writable key: %s", c)
	}
}

func TestHostkeyBackup(t *testing.T) {
	k := newOrgKey(t)
	f := newFixture(t)
	sshd := filepath.Join(f.env.Etc, "ssh")
	_ = os.MkdirAll(sshd, 0o755)
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	blk, _ := ssh.MarshalPrivateKey(key, "")
	p := filepath.Join(sshd, "ssh_host_ed25519_key")
	_ = os.WriteFile(p, pem.EncodeToMemory(blk), 0o600)
	f.t_ += "hostkey " + p + "\nhostkey /etc/elsewhere/ssh_host_rsa_key\nhostkey " + filepath.Join(sshd, "ssh_host_rsa_key") + "\n"
	ok, data, c := f.call(`{"action":"hostkey_backup","_credentialKey":` + k.json + `}`)
	if !ok {
		t.Fatal(c)
	}
	if strings.Contains(string(data), "PRIVATE KEY") {
		t.Fatal("private key in result")
	}
	rows := sealedOf(t, data)
	if len(rows) != 1 || rows[0].Path != p {
		t.Fatalf("rows: %+v", rows)
	}
	if b, err := k.open(t, rows[0], testOrg, testKey); err != nil || !strings.Contains(string(b), "OPENSSH PRIVATE KEY") {
		t.Errorf("open: %v", err)
	}
	var r struct{ Skipped map[string]string }
	_ = json.Unmarshal(data, &r)
	if len(r.Skipped) != 2 {
		t.Errorf("skipped: %v", r.Skipped)
	}
	// Open to the world: refused, nothing sealed.
	_ = os.Chmod(p, 0o644)
	if ok, _, c = f.call(`{"action":"hostkey_backup","_credentialKey":` + k.json + `}`); ok || c != "not_found" {
		t.Errorf("readable host key: ok=%v %s", ok, c)
	}
}

func TestLastAdminKeyNeedsConfirmation(t *testing.T) {
	f := newFixture(t)
	k1 := newKey(t, "one")
	if ok, _, c := f.call(`{"action":"authkey_add","user":"alice","key":` + q(k1) + `}`); !ok {
		t.Fatal(c)
	}
	id := lineID(k1)
	if ok, _, c := f.call(`{"action":"authkey_remove","user":"alice","keyId":"` + id + `"}`); ok || c != "last_admin_key" {
		t.Fatalf("without confirmation: %s", c)
	}
	if ok, _, c := f.call(`{"action":"authkey_remove","user":"alice","keyId":"` + id + `","confirmLastKey":true}`); !ok {
		t.Fatalf("confirmed: %s", c)
	}
}

func TestSecretNeverPrints(t *testing.T) {
	var p keyParams
	if err := json.Unmarshal([]byte(`{"secret":"TOPSECRETTEXT"}`), &p); err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{fmt.Sprint(p), fmt.Sprintf("%v %+v %#v %s", p.Secret, p, p, p.Secret)} {
		if strings.Contains(s, "TOPSECRETTEXT") {
			t.Errorf("secret printed: %s", s)
		}
	}
	b, _ := json.Marshal(p)
	if strings.Contains(string(b), "TOPSECRETTEXT") {
		t.Error("secret marshalled")
	}
	p.Secret.Wipe()
	if strings.Contains(string(p.Secret), "T") {
		t.Error("not wiped")
	}
}
