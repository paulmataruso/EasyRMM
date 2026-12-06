//go:build linux

package sshmgr

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/subtle"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"golang.org/x/crypto/ssh"
	"golang.org/x/sys/unix"
)

// User key pairs and host key backups (ADR-0102, S1c). A private key is
// generated in Go, written only into the user's own .ssh folder (owner and
// group of the user, mode 0600, label restored), and leaves the computer only
// sealed (seal.go). It is never in a result, an error or a log line.

func init() {
	Register("userkey_generate", userkeyGenerate)
	Register("userkey_backup", userkeyBackup)
	Register("userkey_restore", userkeyRestore)
	Register("hostkey_backup", hostkeyBackup)
}

// MaxPrivateKeyBytes bounds a private key the agent reads or accepts.
const MaxPrivateKeyBytes = 8192

type keyParams struct {
	Action string `json:"action"`
	User   string `json:"user"`
	// Name is the key pair's file name (id_ed25519, id_rsa, ...).
	Name string `json:"name"`
	// Type is ed25519 (default), ecdsa or rsa.
	Type string `json:"type"`
	// Bits is the key size: rsa 3072 (default) or 4096; ecdsa 256, 384 or 521.
	Bits    int    `json:"bits"`
	Comment string `json:"comment"`
	// Backup seals a generated key (default true).
	Backup *bool `json:"backup"`
	// Fingerprint is the SHA-256 fingerprint the restored key must have.
	Fingerprint string `json:"fingerprint"`
	// Secret is the private key to restore (OpenSSH text).
	Secret Secret `json:"secret"`
	// CredentialKey is added by the server to an action that seals.
	CredentialKey *CredentialKey `json:"_credentialKey"`
}

var pairFile = regexp.MustCompile(`^id_(ed25519|rsa|ecdsa)(_sk)?$`)

func pairNameOK(n string) bool { return slices.Contains(pairNames, n) && pairFile.MatchString(n) }

// generate makes a key pair of the type asked for.
func generate(typ string, bits int) (crypto.PrivateKey, string, error) {
	switch typ {
	case "", "ed25519":
		_, k, err := ed25519.GenerateKey(rand.Reader)
		return k, "id_ed25519", err
	case "ecdsa":
		var c elliptic.Curve
		switch bits {
		case 0, 256:
			c = elliptic.P256()
		case 384:
			c = elliptic.P384()
		case 521:
			c = elliptic.P521()
		default:
			return nil, "", Fail("bad_params", "ECDSA keys are 256, 384 or 521 bits.")
		}
		k, err := ecdsa.GenerateKey(c, rand.Reader)
		return k, "id_ecdsa", err
	case "rsa":
		if bits == 0 {
			bits = 3072
		}
		if bits != 3072 && bits != 4096 {
			return nil, "", Fail("bad_params", "RSA keys are 3072 or 4096 bits.")
		}
		k, err := rsa.GenerateKey(rand.Reader, bits)
		return k, "id_rsa", err
	}
	return nil, "", Fail("bad_params", "The key type is not one of ed25519, ecdsa or rsa.")
}

// createFile makes a new file in the folder (it must not exist) with the
// given mode, owned by uid:gid.
func (d *SafeDir) createFile(name string, data []byte, mode uint32, uid, gid int) error {
	fd, err := unix.Openat(d.fd, name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		if errors.Is(err, unix.EEXIST) {
			return Fail("key_exists", "A key of that name is already there.")
		}
		return Fail("io_error", "Could not create the key file.")
	}
	f := os.NewFile(uintptr(fd), name)
	ok := false
	defer func() {
		_ = f.Close()
		if !ok {
			_ = unix.Unlinkat(d.fd, name, 0)
		}
	}()
	if err := unix.Fchown(fd, uid, gid); err != nil {
		return Fail("io_error", "Could not give the key file to its user.")
	}
	if err := unix.Fchmod(fd, mode); err != nil {
		return Fail("io_error", "Could not set the key file's mode.")
	}
	if _, err := f.Write(data); err != nil {
		return Fail("io_error", "Could not write the key file.")
	}
	if err := f.Sync(); err != nil {
		return Fail("io_error", "Could not save the key file.")
	}
	ok = true
	return nil
}

func (d *SafeDir) remove(name string) { _ = unix.Unlinkat(d.fd, name, 0) }

// pairDir opens the user's .ssh folder, creating it when asked.
func pairDir(a Account, create bool) (*SafeDir, error) {
	home, err := OpenHome(a.Home, a.UID)
	if err != nil {
		return nil, err
	}
	defer home.Close()
	return home.Sub(keysDirName, a.UID, a.GID, create)
}

// publicLine is the .pub file's text.
func publicLine(pub ssh.PublicKey, comment string) []byte {
	b := trimNL(ssh.MarshalAuthorizedKey(pub))
	if comment = clean(comment, 200); comment != "" {
		b = append(b, ' ')
		b = append(b, comment...)
	}
	return append(b, '\n')
}

func hostComment(user, c string) string {
	if c = clean(c, 200); c != "" {
		return c
	}
	h, _ := os.Hostname()
	return user + "@" + clean(h, 100)
}

func wantBackup(p keyParams) bool { return p.Backup == nil || *p.Backup }

func userkeyGenerate(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p keyParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	defer p.Secret.Wipe()
	if len(p.Secret) != 0 {
		return nil, Fail("bad_params", "The action's parameters are not valid.")
	}
	var sealer *Sealer
	if wantBackup(p) {
		var err error
		if sealer, err = NewSealer(p.CredentialKey); err != nil {
			return nil, err
		}
	}
	a, err := loginAccount(e, p.User)
	if err != nil {
		return nil, err
	}
	key, name, err := generate(p.Type, p.Bits)
	if err != nil {
		if _, ok := errAs(err); ok {
			return nil, err
		}
		return nil, Fail("io_error", "The key could not be made.")
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		return nil, Fail("io_error", "The key could not be made.")
	}
	block, err := ssh.MarshalPrivateKey(key, hostComment(a.Name, p.Comment))
	if err != nil {
		return nil, Fail("io_error", "The key could not be made.")
	}
	private := pem.EncodeToMemory(block)
	defer clear(private)
	pub := signer.PublicKey()
	res := map[string]any{"user": a.Name, "path": filepath.Join(a.Home, keysDirName, name), "type": pub.Type(), "bits": keyBits(pub),
		"fingerprint": ssh.FingerprintSHA256(pub), "publicKey": string(trimNL(ssh.MarshalAuthorizedKey(pub)))}
	// Seal before anything is written, so a key that cannot be backed up is
	// not left on the computer without the backup the operator asked for.
	if sealer != nil {
		s, err := sealer.Seal(filepath.Join(a.Home, keysDirName, name), private, pub)
		if err != nil {
			return nil, err
		}
		res["sealed"] = []Sealed{s}
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	dir, err := pairDir(a, true)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	if dir.Has(name) || dir.Has(name+".pub") {
		return nil, Fail("key_exists", "That user already has a key of this type. Back it up, or remove it first.")
	}
	if err := dir.createFile(name, private, 0o600, a.UID, a.GID); err != nil {
		return nil, err
	}
	if err := dir.createFile(name+".pub", publicLine(pub, hostComment(a.Name, p.Comment)), 0o644, a.UID, a.GID); err != nil {
		dir.remove(name)
		return nil, err
	}
	if w := e.restorecon(ctx, filepath.Join(a.Home, keysDirName), filepath.Join(a.Home, keysDirName, name), filepath.Join(a.Home, keysDirName, name+".pub")); w != "" {
		res["warning"] = w
	}
	return res, nil
}

// readPair reads a user's private key file through the safe folder. A key
// with a passphrase is refused: it could not be restored as a usable file
// without asking for the passphrase, and the agent never holds one.
func readPair(a Account, name string) ([]byte, ssh.PublicKey, error) {
	dir, err := pairDir(a, false)
	if err != nil {
		return nil, nil, err
	}
	defer dir.Close()
	data, _, err := dir.ReadFile(name, a.UID)
	if err != nil {
		return nil, nil, err
	}
	if data == nil {
		return nil, nil, Fail("not_found", "That user has no private key of that name.")
	}
	pub, err := privatePublic(data)
	if err != nil {
		clear(data)
		return nil, nil, err
	}
	return data, pub, nil
}

// privatePublic gives the public half of an OpenSSH or PEM private key. The
// parse errors of the library are not passed on.
func privatePublic(data []byte) (ssh.PublicKey, error) {
	k, err := ssh.ParseRawPrivateKey(data)
	if err != nil {
		var pm *ssh.PassphraseMissingError
		if errors.As(err, &pm) {
			return nil, Fail("passphrase_protected", "That key has a passphrase; it cannot be backed up.")
		}
		return nil, Fail("bad_key", "That is not a private key this agent can read.")
	}
	s, err := ssh.NewSignerFromKey(k)
	if err != nil {
		return nil, Fail("bad_key", "That is not a private key this agent can read.")
	}
	return s.PublicKey(), nil
}

func userkeyBackup(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p keyParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	defer p.Secret.Wipe()
	if !pairNameOK(p.Name) || len(p.Secret) != 0 {
		return nil, Fail("bad_params", "The action's parameters are not valid.")
	}
	sealer, err := NewSealer(p.CredentialKey)
	if err != nil {
		return nil, err
	}
	a, err := loginAccount(e, p.User)
	if err != nil {
		return nil, err
	}
	data, pub, err := readPair(a, p.Name)
	if err != nil {
		return nil, err
	}
	defer clear(data)
	s, err := sealer.Seal(filepath.Join(a.Home, keysDirName, p.Name), data, pub)
	if err != nil {
		return nil, err
	}
	return map[string]any{"user": a.Name, "sealed": []Sealed{s}}, nil
}

func userkeyRestore(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p keyParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	defer p.Secret.Wipe()
	if !pairNameOK(p.Name) || p.Fingerprint == "" || len(p.Secret) == 0 || len(p.Secret) > MaxPrivateKeyBytes {
		return nil, Fail("bad_params", "The action's parameters are not valid.")
	}
	a, err := loginAccount(e, p.User)
	if err != nil {
		return nil, err
	}
	pub, err := privatePublic(p.Secret)
	if err != nil {
		return nil, err
	}
	fp := ssh.FingerprintSHA256(pub)
	if subtle.ConstantTimeCompare([]byte(fp), []byte(p.Fingerprint)) != 1 {
		return nil, Fail("fingerprint_mismatch", "The saved key is not the key that was expected. Nothing was written.")
	}
	body := append([]byte(nil), p.Secret...)
	defer clear(body)
	if !strings.HasSuffix(string(body), "\n") {
		body = append(body, '\n')
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	dir, err := pairDir(a, true)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	if dir.Has(p.Name) {
		return nil, Fail("key_exists", "That user already has a private key of that name.")
	}
	if err := dir.createFile(p.Name, body, 0o600, a.UID, a.GID); err != nil {
		return nil, err
	}
	pubFile := p.Name + ".pub"
	if !dir.Has(pubFile) {
		if err := dir.createFile(pubFile, publicLine(pub, hostComment(a.Name, "")), 0o644, a.UID, a.GID); err != nil {
			dir.remove(p.Name)
			return nil, err
		}
	}
	res := map[string]any{"user": a.Name, "path": filepath.Join(a.Home, keysDirName, p.Name), "fingerprint": fp}
	if w := e.restorecon(ctx, filepath.Join(a.Home, keysDirName), filepath.Join(a.Home, keysDirName, p.Name), filepath.Join(a.Home, keysDirName, pubFile)); w != "" {
		res["warning"] = w
	}
	return res, nil
}

var hostKeyFile = regexp.MustCompile(`^ssh_host_[a-z0-9_]+_key$`)

// readHostKey reads one host private key: a regular file of root's (or the
// agent's user), not open to the world, not a link.
func readHostKey(path string) ([]byte, error) {
	fd, err := unix.Open(path, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, asRefusal(err, "The host key")
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return nil, Fail("io_error", "Could not read the host key.")
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink > 1 {
		return nil, Fail("unsafe_permissions", "The host key is not a plain file.")
	}
	if (int(st.Uid) != 0 && int(st.Uid) != os.Geteuid()) || st.Mode&0o027 != 0 {
		return nil, Fail("unsafe_permissions", "The host key is not owned by root or is open to others.")
	}
	data, err := io.ReadAll(io.LimitReader(f, MaxPrivateKeyBytes+1))
	if err != nil || len(data) > MaxPrivateKeyBytes {
		return nil, Fail("io_error", "Could not read the host key.")
	}
	return data, nil
}

func hostkeyBackup(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p keyParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	defer p.Secret.Wipe()
	if len(p.Secret) != 0 {
		return nil, Fail("bad_params", "The action's parameters are not valid.")
	}
	sealer, err := NewSealer(p.CredentialKey)
	if err != nil {
		return nil, err
	}
	_, vals, err := EffectiveConfig(ctx, e, "", "", "")
	if err != nil {
		return nil, err
	}
	sshDir := filepath.Join(e.Etc, "ssh")
	var sealed []Sealed
	skipped := map[string]string{}
	for _, path := range vals["hostkey"] {
		if filepath.Dir(path) != sshDir || !hostKeyFile.MatchString(filepath.Base(path)) {
			skipped[clean(path, 300)] = "path_not_supported"
			continue
		}
		data, err := readHostKey(path)
		if err != nil {
			skipped[path] = codeOf(err)
			continue
		}
		pub, err := privatePublic(data)
		if err != nil {
			clear(data)
			skipped[path] = codeOf(err)
			continue
		}
		s, err := sealer.Seal(path, data, pub)
		clear(data)
		if err != nil {
			return nil, err
		}
		sealed = append(sealed, s)
	}
	if len(sealed) == 0 {
		return nil, Fail("not_found", "No host key could be read to back up.")
	}
	res := map[string]any{"sealed": sealed}
	if len(skipped) > 0 {
		res["skipped"] = skipped
	}
	return res, nil
}

func codeOf(err error) string {
	if ae, ok := errAs(err); ok {
		return ae.Code
	}
	return "io_error"
}
