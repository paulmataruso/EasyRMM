//go:build linux

package sshmgr

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"path/filepath"
	"strings"
	"sync"

	"golang.org/x/crypto/ssh"
)

func init() {
	Register("authkey_add", authkeyAdd)
	Register("authkey_remove", authkeyRemove)
}

const (
	keysDirName  = ".ssh"
	keysFileName = "authorized_keys"
	maxKeyLine   = 8192
)

// writeMu serializes writes to authorized_keys files inside this agent.
var writeMu sync.Mutex

// KeyInfo is a public key as the console shows it. It never holds the line's
// text: ID is the SHA-256 of the line.
type KeyInfo struct {
	// ID names the line (first 16 hex digits of the SHA-256 of its text).
	ID   string `json:"id"`
	Line int    `json:"line"`
	// Unparsable: the line is not a key; only ID is given.
	Unparsable  bool     `json:"unparsable,omitempty"`
	Type        string   `json:"type,omitempty"`
	Bits        int      `json:"bits,omitempty"`
	Fingerprint string   `json:"fingerprint,omitempty"`
	Comment     string   `json:"comment,omitempty"`
	Options     []string `json:"options,omitempty"`
	// Refused lists options EasyRMM does not write; the line is shown, and
	// still works for sshd.
	Refused []string `json:"unmanagedOptions,omitempty"`
}

func lineID(line string) string {
	sum := sha256.Sum256([]byte(line))
	return hex.EncodeToString(sum[:])[:16]
}

// keyBits is the size of a key in bits, where the notion applies.
func keyBits(pub ssh.PublicKey) int {
	cp, ok := pub.(ssh.CryptoPublicKey)
	if !ok {
		return 0
	}
	switch k := cp.CryptoPublicKey().(type) {
	case *rsa.PublicKey:
		return k.N.BitLen()
	case *ecdsa.PublicKey:
		return k.Curve.Params().BitSize
	case ed25519.PublicKey:
		return 256
	}
	return 0
}

// optionAllowed is the whitelist of §4.6: from=, expiry-time=, restrict and
// the no-* switches.
func optionAllowed(opt string) bool {
	name, _, _ := strings.Cut(opt, "=")
	name = strings.ToLower(name)
	switch {
	case name == "from" || name == "expiry-time":
		return strings.Contains(opt, "=")
	case name == "restrict":
		return !strings.Contains(opt, "=")
	case strings.HasPrefix(name, "no-"):
		return !strings.Contains(opt, "=")
	}
	return false
}

func parseKeyLine(line string, n int) KeyInfo {
	ki := KeyInfo{ID: lineID(line), Line: n}
	pub, comment, opts, _, err := ssh.ParseAuthorizedKey([]byte(line))
	if err != nil {
		return KeyInfo{ID: ki.ID, Line: n, Unparsable: true}
	}
	ki.Type, ki.Bits, ki.Fingerprint = pub.Type(), keyBits(pub), ssh.FingerprintSHA256(pub)
	ki.Comment = clean(comment, 200)
	for _, o := range opts {
		ki.Options = append(ki.Options, clean(o, 300))
		if !optionAllowed(o) {
			ki.Refused = append(ki.Refused, strings.ToLower(strings.SplitN(o, "=", 2)[0]))
		}
	}
	return ki
}

// parseKeysFile lists the keys of a file: comments and blank lines are not
// keys; a line that is neither comes back as an unparsable entry.
func parseKeysFile(data []byte) []KeyInfo {
	var out []KeyInfo
	for i, raw := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		out = append(out, parseKeyLine(line, i+1))
	}
	return out
}

// keysFileSupported: sshd reads the file this manager writes.
func keysFileSupported(vals map[string][]string) bool {
	files := fields(vals, "authorizedkeysfile")
	if len(files) == 0 {
		return true
	}
	for _, f := range files {
		if f == ".ssh/authorized_keys" || f == "%h/.ssh/authorized_keys" {
			return true
		}
	}
	return false
}

// readUserKeys reads one user's authorized_keys through safe descriptors.
func readUserKeys(a Account) ([]byte, FileID, *SafeDir, error) {
	home, err := OpenHome(a.Home, a.UID)
	if err != nil {
		return nil, FileID{}, nil, err
	}
	dir, err := home.Sub(keysDirName, a.UID, a.GID, false)
	home.Close()
	if err != nil {
		if ae, ok := errAs(err); ok && ae.Code == "not_found" {
			return nil, FileID{}, nil, nil
		}
		return nil, FileID{}, nil, err
	}
	data, id, err := dir.ReadFile(keysFileName, a.UID)
	if err != nil {
		dir.Close()
		return nil, FileID{}, nil, err
	}
	return data, id, dir, nil
}

// UserKeys lists a user's keys; a refusal comes back as its code, never as a
// failure of the whole listing.
func UserKeys(a Account) (keys []KeyInfo, problem string) {
	data, _, dir, err := readUserKeys(a)
	if dir != nil {
		dir.Close()
	}
	if err != nil {
		if ae, ok := errAs(err); ok {
			return nil, ae.Code
		}
		return nil, "io_error"
	}
	return parseKeysFile(data), ""
}

type authkeyParams struct {
	Action string `json:"action"`
	User   string `json:"user"`
	// Key is one authorized_keys line (authkey_add).
	Key string `json:"key"`
	// KeyID is the line's ID from the listing (authkey_remove).
	KeyID string `json:"keyId"`
	// ConfirmLastKey is set only after the operator typed the confirmation:
	// the last administrator key may then go (S1c).
	ConfirmLastKey bool `json:"confirmLastKey,omitempty"`
}

// ValidateNewKey checks a pasted line and returns it as it will be written.
func ValidateNewKey(raw string) (string, KeyInfo, error) {
	if len(raw) > maxKeyLine {
		return "", KeyInfo{}, Fail("bad_key", "The key is too long.")
	}
	if strings.Contains(raw, "PRIVATE KEY") || strings.HasPrefix(strings.TrimSpace(raw), "-----") {
		return "", KeyInfo{}, Fail("private_key_refused", "That looks like a private key. Only a public key can be added.")
	}
	raw = strings.TrimRight(raw, "\r\n")
	if strings.ContainsAny(raw, "\r\n\x00") {
		return "", KeyInfo{}, Fail("bad_key", "Give one key on one line.")
	}
	line := strings.TrimSpace(raw)
	pub, _, opts, rest, err := ssh.ParseAuthorizedKey([]byte(line))
	if err != nil {
		return "", KeyInfo{}, Fail("bad_key", "That is not a public key line.")
	}
	if len(strings.TrimSpace(string(rest))) != 0 {
		return "", KeyInfo{}, Fail("bad_key", "Give one key on one line.")
	}
	for _, o := range opts {
		if !optionAllowed(o) {
			name := strings.ToLower(strings.SplitN(o, "=", 2)[0])
			return "", KeyInfo{}, Fail("option_refused", "The option \""+clean(name, 40)+"\" is not allowed. Allowed: from, expiry-time, restrict, no-*.")
		}
	}
	switch pub.Type() {
	case "ssh-dss":
		return "", KeyInfo{}, Fail("weak_key", "DSA keys are not accepted.")
	case ssh.KeyAlgoRSA:
		if keyBits(pub) < 2048 {
			return "", KeyInfo{}, Fail("weak_key", "RSA keys under 2048 bits are not accepted.")
		}
	}
	return line, parseKeyLine(line, 0), nil
}

// loginAccount finds the account and checks it can hold keys.
func loginAccount(e *Env, name string) (Account, error) {
	a, ok := find(ReadAccounts(e.Etc, e.Now().Unix()/86400), name)
	if !ok {
		return Account{}, Fail("no_such_user", "There is no such user on this computer.")
	}
	if !a.Login {
		return Account{}, Fail("not_a_login_account", "That account cannot sign in (system account or no shell).")
	}
	return a, nil
}

func (e *Env) restorecon(ctx context.Context, paths ...string) string {
	if e.SELinux == nil || !e.SELinux() {
		return ""
	}
	args := append([]string{"-F"}, paths...)
	if out, err := e.Run(ctx, "restorecon", args...); err != nil || out.Code != 0 {
		return "restorecon_failed"
	}
	return ""
}

func authkeyAdd(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p authkeyParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	line, info, err := ValidateNewKey(p.Key)
	if err != nil {
		return nil, err
	}
	a, err := loginAccount(e, p.User)
	if err != nil {
		return nil, err
	}
	_, vals, err := EffectiveConfig(ctx, e, a.Name, "", "")
	if err != nil {
		return nil, err
	}
	if !keysFileSupported(vals) {
		return nil, Fail("keys_file_unsupported", "sshd reads another keys file than .ssh/authorized_keys.")
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	home, err := OpenHome(a.Home, a.UID)
	if err != nil {
		return nil, err
	}
	defer home.Close()
	dir, err := home.Sub(keysDirName, a.UID, a.GID, true)
	if err != nil {
		return nil, err
	}
	defer dir.Close()
	data, id, err := dir.ReadFile(keysFileName, a.UID)
	if err != nil {
		return nil, err
	}
	for _, k := range parseKeysFile(data) {
		if k.Fingerprint == info.Fingerprint && strings.Join(k.Options, ",") == strings.Join(info.Options, ",") {
			return map[string]any{"changed": false, "id": k.ID, "fingerprint": k.Fingerprint, "reason": "already_present"}, nil
		}
	}
	body := string(data)
	if body != "" && !strings.HasSuffix(body, "\n") {
		body += "\n"
	}
	body += line + "\n"
	if err := dir.WriteFile(keysFileName, []byte(body), a.UID, a.GID, id); err != nil {
		return nil, err
	}
	res := map[string]any{"changed": true, "id": lineID(line), "fingerprint": info.Fingerprint, "type": info.Type, "bits": info.Bits}
	if w := e.restorecon(ctx, filepath.Join(a.Home, keysDirName), filepath.Join(a.Home, keysDirName, keysFileName)); w != "" {
		res["warning"] = w
	}
	if !Allowed(vals, a) {
		res["notAllowed"] = true
	}
	return res, nil
}

func authkeyRemove(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p authkeyParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	if p.KeyID == "" || len(p.KeyID) != 16 || strings.Trim(p.KeyID, "0123456789abcdef") != "" {
		return nil, Fail("bad_params", "The action's parameters are not valid.")
	}
	accts := ReadAccounts(e.Etc, e.Now().Unix()/86400)
	a, ok := find(accts, p.User)
	if !ok {
		return nil, Fail("no_such_user", "There is no such user on this computer.")
	}
	_, vals, err := EffectiveConfig(ctx, e, a.Name, "", "")
	if err != nil {
		return nil, err
	}
	if !keysFileSupported(vals) {
		return nil, Fail("keys_file_unsupported", "sshd reads another keys file than .ssh/authorized_keys.")
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	data, id, dir, err := readUserKeys(a)
	if err != nil {
		return nil, err
	}
	if dir == nil {
		return nil, Fail("key_not_found", "That key is not in the file any more.")
	}
	defer dir.Close()
	var kept []string
	removed := 0
	for _, l := range strings.Split(string(data), "\n") {
		t := strings.TrimSpace(strings.TrimSuffix(l, "\r"))
		if t != "" && !strings.HasPrefix(t, "#") && lineID(t) == p.KeyID {
			removed++
			continue
		}
		kept = append(kept, l)
	}
	if removed == 0 {
		return nil, Fail("key_not_found", "That key is not in the file any more.")
	}
	if a.Admin && !p.ConfirmLastKey {
		if err := lastAdminKey(ctx, e, accts, a, p.KeyID, vals); err != nil {
			return nil, err
		}
	}
	body := strings.Join(kept, "\n")
	if err := dir.WriteFile(keysFileName, []byte(body), a.UID, a.GID, id); err != nil {
		return nil, err
	}
	res := map[string]any{"changed": true, "removed": removed}
	if w := e.restorecon(ctx, filepath.Join(a.Home, keysDirName, keysFileName)); w != "" {
		res["warning"] = w
	}
	return res, nil
}

// lastAdminKey refuses a removal after which no administrator could sign in:
// no administrator would hold a key, and the removed key's owner could not
// use a password either (password sign-in off, or the password locked).
func lastAdminKey(ctx context.Context, e *Env, accts []Account, target Account, removedID string, vals map[string][]string) error {
	for _, a := range accts {
		if !a.Admin || !a.Login || a.Expired || !Allowed(vals, a) {
			continue
		}
		keys, _ := UserKeys(a)
		for _, k := range keys {
			if k.Unparsable || (a.Name == target.Name && k.ID == removedID) {
				continue
			}
			return nil
		}
	}
	if pw := vals["passwordauthentication"]; len(pw) > 0 && pw[0] == "yes" && !target.Locked {
		return nil
	}
	return Fail("last_admin_key", "This is the last key that lets an administrator sign in. Add another administrator key first.")
}
