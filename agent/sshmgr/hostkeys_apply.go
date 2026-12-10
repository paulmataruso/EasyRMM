//go:build linux

package sshmgr

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/google/uuid"
	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
)

// Host keys: regenerate and restore, each behind keep-or-revert (ADR-0102).
//
// A private key is read into memory only to be sealed to the organization's
// credential key or to be written. It never appears in a result, a log line
// or an error: results hold public keys, fingerprints and sealed bytes.

func init() {
	Register("hostkey_regenerate", hostkeyRegenerate)
	Register("hostkey_restore", hostkeyRestore)
}

const maxKeyFile = 64 << 10

// credKey is the organization's credential key, added by the server to an
// action that seals (the server-only parameter _credentialKey).
type credKey struct {
	ID        string `json:"id"`
	Org       string `json:"org"`
	PublicKey string `json:"publicKey"`
}

type hostkeyParams struct {
	Action string `json:"action"`
	OpID   string `json:"opId"`
	Path   string `json:"path"`
	Window int    `json:"windowSeconds"`
	// CredentialKey is for hostkey_regenerate.
	CredentialKey *credKey `json:"_credentialKey"`
	// For hostkey_restore: the key to put back, and the fingerprint the
	// caller expects it to have.
	Fingerprint string `json:"fingerprint"`
	PrivateKey  string `json:"privateKey"`
}

// SealedKey is a private key sealed to the organization's credential key. The
// server stores it as a credential of the kind ssh_host_key.
type SealedKey struct {
	Role         string `json:"role"`
	Path         string `json:"path"`
	KeyType      string `json:"keyType"`
	Bits         int    `json:"bits,omitempty"`
	Fingerprint  string `json:"fingerprint"`
	PublicKey    string `json:"publicKey"`
	CredentialID string `json:"credentialId"`
	KeyID        string `json:"keyId"`
	Enc          string `json:"enc"`
	CT           string `json:"ct"`
}

func (c *credKey) parse() (id, org uuid.UUID, pub []byte, err error) {
	if c == nil {
		return id, org, nil, Fail("keystore_unavailable", "Keys cannot be backed up yet, so a host key is not replaced. The keystore must be set up.")
	}
	bad := Fail("keystore_unavailable", "The organization's credential key is not usable.")
	if id, err = uuid.Parse(c.ID); err != nil {
		return id, org, nil, bad
	}
	if org, err = uuid.Parse(c.Org); err != nil {
		return id, org, nil, bad
	}
	if pub, err = base64.StdEncoding.DecodeString(c.PublicKey); err != nil || len(pub) != 32 {
		return id, org, nil, bad
	}
	return id, org, pub, nil
}

// sealPrivate seals one private key (OpenSSH text) for the server. The
// credential ID is made here: the seal is bound to it.
func sealPrivate(c *credKey, role, path string, priv []byte, pub ssh.PublicKey) (*SealedKey, error) {
	keyID, org, pk, err := c.parse()
	if err != nil {
		return nil, err
	}
	cred := uuid.New()
	ctx := escrowcrypto.Context{Org: org.String(), Device: "credential", Volume: cred.String(), Protector: "secret", OrgKey: keyID.String()}
	enc, ct, err := escrowcrypto.SealRaw(pk, ctx.Info(), priv)
	if err != nil {
		return nil, Fail("seal_failed", "The key could not be sealed.")
	}
	return &SealedKey{
		Role: role, Path: path, KeyType: pub.Type(), Bits: keyBits(pub), Fingerprint: ssh.FingerprintSHA256(pub),
		PublicKey: strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub))), CredentialID: cred.String(), KeyID: keyID.String(),
		Enc: base64.StdEncoding.EncodeToString(enc), CT: base64.StdEncoding.EncodeToString(ct),
	}, nil
}

// readKeyFile reads a host key's private file: a regular file, not a link.
func readKeyFile(path string) ([]byte, os.FileInfo, error) {
	st, err := os.Lstat(path)
	if err != nil || !st.Mode().IsRegular() || st.Size() > maxKeyFile {
		return nil, nil, Fail("key_unreadable", "The host key file cannot be read here.")
	}
	b, err := os.ReadFile(path) //nolint:gosec // a path from sshd's own HostKey lines
	if err != nil {
		return nil, nil, Fail("key_unreadable", "The host key file cannot be read here.")
	}
	return b, st, nil
}

// parsePrivate reads an unencrypted OpenSSH or PEM private key.
func parsePrivate(b []byte) (ssh.Signer, error) {
	s, err := ssh.ParsePrivateKey(b)
	if err != nil {
		var pm *ssh.PassphraseMissingError
		if asPassphrase(err, &pm) {
			return nil, Fail("key_encrypted", "That key has a passphrase. Only keys without one can be handled here.")
		}
		return nil, Fail("bad_key", "That is not a private key this manager can read.")
	}
	return s, nil
}

func asPassphrase(err error, target **ssh.PassphraseMissingError) bool {
	pm, ok := err.(*ssh.PassphraseMissingError) //nolint:errorlint // the library returns it unwrapped
	if ok {
		*target = pm
	}
	return ok
}

// hostKeyPath checks that path is one of sshd's own HostKey files.
func hostKeyPath(vals map[string][]string, path string) error {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return Fail("bad_params", "The host key path is not valid.")
	}
	for _, p := range vals["hostkey"] {
		if p == path {
			return nil
		}
	}
	return Fail("not_a_host_key", "sshd does not use that file as a host key.")
}

func algsFor(pub ssh.PublicKey) []string {
	switch pub.Type() {
	case ssh.KeyAlgoED25519:
		return []string{ssh.KeyAlgoED25519}
	case ssh.KeyAlgoECDSA256, ssh.KeyAlgoECDSA384, ssh.KeyAlgoECDSA521:
		return []string{pub.Type()}
	case ssh.KeyAlgoRSA:
		return []string{ssh.KeyAlgoRSASHA512, ssh.KeyAlgoRSASHA256}
	}
	return nil
}

// generateLike makes a new key of the same type (and size) as old.
func generateLike(old ssh.PublicKey) (priv any, err error) {
	switch old.Type() {
	case ssh.KeyAlgoED25519:
		_, k, err := ed25519.GenerateKey(rand.Reader)
		return k, err
	case ssh.KeyAlgoECDSA256:
		return ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	case ssh.KeyAlgoECDSA384:
		return ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	case ssh.KeyAlgoECDSA521:
		return ecdsa.GenerateKey(elliptic.P521(), rand.Reader)
	case ssh.KeyAlgoRSA:
		bits := keyBits(old)
		if bits < 3072 {
			bits = 3072
		}
		if bits > 4096 {
			bits = 4096
		}
		return rsa.GenerateKey(rand.Reader, bits)
	}
	return nil, Fail("unsupported_key", "That key type cannot be regenerated here.")
}

func marshalPrivate(priv any) ([]byte, error) {
	blk, err := ssh.MarshalPrivateKey(priv, "")
	if err != nil {
		return nil, Fail("internal", "The new key could not be written out.")
	}
	return pem.EncodeToMemory(blk), nil
}

// keepOwnerOrNew is the mode a rewritten key file keeps, or def for a file
// that does not exist yet.
func keepOrDefault(path string, def os.FileMode) os.FileMode {
	if st, err := os.Lstat(path); err == nil {
		return st.Mode().Perm()
	}
	return def
}

// armKeyChange arms a change of the key files, and returns a function that
// takes the change back out.
func armKeyChange(ctx context.Context, e *Env, op string, win int, files ...string) (revert func(), err error) {
	args := append([]string{op, ChangeModule, strconv.Itoa(win), "sshd"}, files...)
	r, _ := runRV(ctx, e, `rv_arm "$@"`, args...)
	if r.Code != "armed" {
		return nil, armFail(r)
	}
	return func() { _ = revertNow(ctx, e, op) }, nil
}

// applyKeyFiles writes the private and public files, tests the configuration
// and reloads sshd, then connects and checks that sshd serves the key whose
// fingerprint is given. On any failure the change is reverted.
func applyKeyFiles(ctx context.Context, e *Env, revert func(), path string, priv []byte, pub ssh.PublicKey) error {
	pubLine := ssh.MarshalAuthorizedKey(pub)
	if err := writeSystemFile(path, priv, keepOrDefault(path, 0o600)); err != nil {
		revert()
		return Fail("write_failed", "The host key could not be written. It is back as it was.")
	}
	if err := writeSystemFile(path+".pub", pubLine, keepOrDefault(path+".pub", 0o644)); err != nil {
		revert()
		return Fail("write_failed", "The public host key could not be written. It is back as it was.")
	}
	if w := e.restorecon(ctx, path, path+".pub"); w != "" {
		revert()
		return Fail("selinux_labels", "The key files could not be labeled for SELinux. They are back as they were.")
	}
	ensureRunSSHD(e)
	if out, err := e.Run(ctx, e.sshd(), "-t"); err != nil || out.Code != 0 {
		revert()
		return Fail("sshd_invalid", "sshd rejected the key; it is back as it was.")
	}
	if msg := e.reloadSSHD(ctx, FindUnit(ctx, e), false); msg != "" {
		revert()
		return Fail("reload_failed", msg)
	}
	_, vals, err := EffectiveConfig(ctx, e, "", "", "")
	if err != nil {
		revert()
		return Fail("probe_failed", "sshd cannot read its configuration after the change; it is back as it was.")
	}
	want := ssh.FingerprintSHA256(pub)
	seen := false
	for _, pr := range probePorts(ctx, e, vals, Ports(vals), algsFor(pub)) {
		if !pr.Banner {
			revert()
			return Fail("probe_failed", "Nothing answers with an SSH banner on port "+strconv.Itoa(pr.Port)+"; the key is back as it was.")
		}
		if pr.Handshake {
			if !containsStr(pr.HostKeys, want) {
				revert()
				return Fail("probe_failed", "sshd does not serve the new host key; it is back as it was.")
			}
			seen = true
		}
	}
	if !seen {
		revert()
		return Fail("probe_failed", "No connection could check the host key; it is back as it was.")
	}
	return nil
}

func hostkeyRegenerate(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p hostkeyParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	if p.PrivateKey != "" || p.Fingerprint != "" {
		return nil, Fail("bad_params", "The action's parameters are not valid.")
	}
	if !opIDRe.MatchString(p.OpID) {
		return nil, Fail("bad_params", "The operation ID is not valid.")
	}
	win, err := windowOf(p.Window)
	if err != nil {
		return nil, err
	}
	// The old key is sealed first: without a keystore that can seal, nothing
	// is replaced.
	if _, _, _, err := p.CredentialKey.parse(); err != nil {
		return nil, err
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	if e.sshd() == "" {
		return nil, Fail("no_sshd", "OpenSSH server is not installed on this computer.")
	}
	if OpenChange(e) != nil {
		return nil, Fail("revert_pending", "Another change on this computer is waiting to be kept or reverted.")
	}
	_, vals, err := EffectiveConfig(ctx, e, "", "", "")
	if err != nil {
		return nil, err
	}
	if err := hostKeyPath(vals, p.Path); err != nil {
		return nil, err
	}
	oldPriv, _, err := readKeyFile(p.Path)
	if err != nil {
		return nil, err
	}
	defer clear(oldPriv)
	oldSigner, err := parsePrivate(oldPriv)
	if err != nil {
		return nil, err
	}
	oldPub := oldSigner.PublicKey()
	backup, err := sealPrivate(p.CredentialKey, "previous", p.Path, oldPriv, oldPub)
	if err != nil {
		return nil, err
	}
	newKey, err := generateLike(oldPub)
	if err != nil {
		return nil, err
	}
	newPriv, err := marshalPrivate(newKey)
	if err != nil {
		return nil, err
	}
	defer clear(newPriv)
	newSigner, err := ssh.ParsePrivateKey(newPriv)
	if err != nil {
		return nil, Fail("internal", "The new key could not be read back.")
	}
	sealedNew, err := sealPrivate(p.CredentialKey, "new", p.Path, newPriv, newSigner.PublicKey())
	if err != nil {
		return nil, err
	}
	revert, err := armKeyChange(ctx, e, p.OpID, win, p.Path, p.Path+".pub")
	if err != nil {
		return nil, err
	}
	if err := applyKeyFiles(ctx, e, revert, p.Path, newPriv, newSigner.PublicKey()); err != nil {
		return nil, err
	}
	return map[string]any{
		"opId": p.OpID, "state": "armed", "deadlineUtc": changeRecord(e, p.OpID).Deadline, "windowSeconds": win,
		"path": p.Path, "previousFingerprint": backup.Fingerprint, "fingerprint": sealedNew.Fingerprint,
		"sealed": []*SealedKey{backup, sealedNew},
	}, nil
}

func hostkeyRestore(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	// The key is in the parameters: the text is wiped when this returns.
	defer clear(raw)
	var p hostkeyParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	key := []byte(p.PrivateKey)
	defer clear(key)
	if p.CredentialKey != nil {
		return nil, Fail("bad_params", "The action's parameters are not valid.")
	}
	if !opIDRe.MatchString(p.OpID) {
		return nil, Fail("bad_params", "The operation ID is not valid.")
	}
	win, err := windowOf(p.Window)
	if err != nil {
		return nil, err
	}
	signer, err := parsePrivate(key)
	if err != nil {
		return nil, err
	}
	pub := signer.PublicKey()
	if p.Fingerprint == "" || ssh.FingerprintSHA256(pub) != p.Fingerprint {
		return nil, Fail("fingerprint_mismatch", "The key is not the one that was asked for. Nothing is changed.")
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	if e.sshd() == "" {
		return nil, Fail("no_sshd", "OpenSSH server is not installed on this computer.")
	}
	if OpenChange(e) != nil {
		return nil, Fail("revert_pending", "Another change on this computer is waiting to be kept or reverted.")
	}
	_, vals, err := EffectiveConfig(ctx, e, "", "", "")
	if err != nil {
		return nil, err
	}
	if err := hostKeyPath(vals, p.Path); err != nil {
		return nil, err
	}
	var previous string
	if old, _, err := readKeyFile(p.Path); err == nil {
		if s, err := ssh.ParsePrivateKey(old); err == nil {
			previous = ssh.FingerprintSHA256(s.PublicKey())
		}
		clear(old)
	}
	if previous == p.Fingerprint {
		return map[string]any{"opId": p.OpID, "state": "unchanged", "fingerprint": p.Fingerprint, "path": p.Path}, nil
	}
	// The key is written as OpenSSH text with a trailing newline.
	if !strings.HasSuffix(string(key), "\n") {
		key = append(key, '\n')
	}
	revert, err := armKeyChange(ctx, e, p.OpID, win, p.Path, p.Path+".pub")
	if err != nil {
		return nil, err
	}
	if err := applyKeyFiles(ctx, e, revert, p.Path, key, pub); err != nil {
		return nil, err
	}
	return map[string]any{
		"opId": p.OpID, "state": "armed", "deadlineUtc": changeRecord(e, p.OpID).Deadline, "windowSeconds": win,
		"path": p.Path, "previousFingerprint": previous, "fingerprint": p.Fingerprint,
	}, nil
}
