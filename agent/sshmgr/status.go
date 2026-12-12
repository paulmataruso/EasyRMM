//go:build linux

package sshmgr

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/crypto/ssh"
)

func init() {
	Register("status", statusAction)
	Register("users", usersAction)
}

// HostKey is a public half of one of sshd's host keys. The private half is
// never read here.
type HostKey struct {
	Path        string `json:"path"`
	Type        string `json:"type,omitempty"`
	Bits        int    `json:"bits,omitempty"`
	Fingerprint string `json:"fingerprint,omitempty"`
	PublicKey   string `json:"publicKey,omitempty"`
	PrivateOK   bool   `json:"privateExists"`
}

// StatusData is the answer to the status action.
type StatusData struct {
	Version  string       `json:"version,omitempty"`
	Binary   string       `json:"binary,omitempty"`
	Unit     Unit         `json:"unit"`
	Systemd  bool         `json:"systemd"`
	Ports    []int        `json:"ports,omitempty"`
	Settings []Setting    `json:"settings,omitempty"`
	Matches  []MatchBlock `json:"matches,omitempty"`
	// Hardening lists the keywords EasyRMM's hardening drop-in sets.
	Hardening []string `json:"hardeningKeys,omitempty"`
	// CryptoPolicy is the system-wide crypto policy (RHEL family).
	CryptoPolicy string    `json:"cryptoPolicy,omitempty"`
	HostKeys     []HostKey `json:"hostKeys,omitempty"`
	Change       *Change   `json:"openChange,omitempty"`
	// ConfigError is what sshd says when it rejects its configuration.
	ConfigError string `json:"configError,omitempty"`
	// KeysFile: sshd reads .ssh/authorized_keys, so keys can be managed.
	KeysFileSupported bool `json:"keysFileSupported"`
	// Container: no systemd, so changes cannot be reverted and are refused.
	Container bool `json:"container,omitempty"`
}

func sshVersion(ctx context.Context, e *Env) string {
	out, err := e.Run(ctx, "ssh", "-V")
	if err != nil {
		return ""
	}
	// "OpenSSH_9.6p1 Ubuntu-3ubuntu13.5, OpenSSL ..." goes to stderr.
	s := out.Stderr
	if s == "" {
		s = out.Stdout
	}
	v, _, _ := strings.Cut(firstLine(s), ",")
	return clean(v, 120)
}

func hostKeys(vals map[string][]string) []HostKey {
	var out []HostKey
	for _, p := range vals["hostkey"] {
		hk := HostKey{Path: clean(p, 300)}
		if _, err := os.Lstat(p); err == nil {
			hk.PrivateOK = true
		}
		b, err := os.ReadFile(p + ".pub") //nolint:gosec // a host key path from sshd -T
		if err == nil && len(b) < 16<<10 {
			if pub, _, _, _, err := ssh.ParseAuthorizedKey(b); err == nil {
				hk.Type, hk.Bits, hk.Fingerprint = pub.Type(), keyBits(pub), ssh.FingerprintSHA256(pub)
				hk.PublicKey = string(trimNL(ssh.MarshalAuthorizedKey(pub)))
			}
		}
		out = append(out, hk)
	}
	return out
}

func cryptoPolicy(etc string) string {
	b, err := os.ReadFile(filepath.Join(etc, "crypto-policies", "config")) //nolint:gosec // a fixed path under etc
	if err != nil {
		return ""
	}
	for _, l := range strings.Split(string(b), "\n") {
		if l = strings.TrimSpace(l); l != "" && !strings.HasPrefix(l, "#") {
			return clean(l, 40)
		}
	}
	return ""
}

func statusAction(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p struct {
		Action string `json:"action"`
	}
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	d := StatusData{Binary: e.sshd(), Change: OpenChange(e), CryptoPolicy: cryptoPolicy(e.Etc), KeysFileSupported: true}
	if d.Binary == "" {
		return nil, Fail("no_sshd", "OpenSSH server is not installed on this computer.")
	}
	d.Systemd = systemdPresent() == nil
	d.Container = !d.Systemd
	if d.Systemd {
		d.Unit = FindUnit(ctx, e)
	}
	d.Version = sshVersion(ctx, e)
	scan := ScanConfig(filepath.Join(e.Etc, "ssh"))
	d.Matches, d.Hardening = scan.Matches, scan.HardeningKeys()
	keys, vals, err := EffectiveConfig(ctx, e, "", "", "")
	if err != nil {
		if ae, ok := errAs(err); ok && ae.Code == "sshd_invalid" {
			d.ConfigError = ae.Msg
			return d, nil
		}
		return nil, err
	}
	d.Ports = Ports(vals)
	d.KeysFileSupported = keysFileSupported(vals)
	for _, k := range keys {
		d.Settings = append(d.Settings, Setting{Key: k, Values: vals[k], Sources: scan.Sources[k]})
	}
	d.HostKeys = hostKeys(vals)
	return d, nil
}

// KeyPair is a user's key pair as listed: public half and fingerprint only.
type KeyPair struct {
	Path        string `json:"path"`
	Type        string `json:"type,omitempty"`
	Bits        int    `json:"bits,omitempty"`
	Fingerprint string `json:"fingerprint,omitempty"`
	Comment     string `json:"comment,omitempty"`
	PublicKey   string `json:"publicKey,omitempty"`
	HasPrivate  bool   `json:"hasPrivate"`
}

// UserEntry is one account in the users answer.
type UserEntry struct {
	Account
	SSHAllowed bool      `json:"sshAllowed"`
	Keys       []KeyInfo `json:"keys"`
	KeyPairs   []KeyPair `json:"keyPairs,omitempty"`
	// Problem is the code that kept the user's files from being read
	// (unsafe_permissions, symlink_refused, hard_linked, ...).
	Problem string `json:"problem,omitempty"`
}

var pairNames = []string{"id_ed25519", "id_rsa", "id_ecdsa", "id_ed25519_sk", "id_ecdsa_sk"}

func userEntry(a Account, vals map[string][]string) UserEntry {
	u := UserEntry{Account: a, SSHAllowed: Allowed(vals, a), Keys: []KeyInfo{}}
	home, err := OpenHome(a.Home, a.UID)
	if err != nil {
		if ae, ok := errAs(err); ok && ae.Code != "not_found" {
			u.Problem = ae.Code
		}
		return u
	}
	defer home.Close()
	dir, err := home.Sub(keysDirName, a.UID, a.GID, false)
	if err != nil {
		if ae, ok := errAs(err); ok && ae.Code != "not_found" {
			u.Problem = ae.Code
		}
		return u
	}
	defer dir.Close()
	data, _, err := dir.ReadFile(keysFileName, a.UID)
	if err != nil {
		if ae, ok := errAs(err); ok {
			u.Problem = ae.Code
		}
	} else {
		u.Keys = append(u.Keys, parseKeysFile(data)...)
	}
	for _, n := range pairNames {
		pub, _, err := dir.ReadFile(n+".pub", a.UID)
		if err != nil || pub == nil {
			continue
		}
		kp := KeyPair{Path: filepath.Join(a.Home, keysDirName, n), HasPrivate: dir.Has(n)}
		if k, c, _, _, err := ssh.ParseAuthorizedKey(pub); err == nil {
			kp.Type, kp.Bits, kp.Fingerprint, kp.Comment = k.Type(), keyBits(k), ssh.FingerprintSHA256(k), clean(c, 200)
			kp.PublicKey = string(trimNL(ssh.MarshalAuthorizedKey(k)))
		}
		u.KeyPairs = append(u.KeyPairs, kp)
	}
	return u
}

const usersPage = 50

func usersAction(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p struct {
		Action  string `json:"action"`
		FromUID int    `json:"fromUid"`
	}
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	_, vals, err := EffectiveConfig(ctx, e, "", "", "")
	if err != nil {
		return nil, err
	}
	// Next is the UID to ask for next, or -1 at the end.
	out := usersAnswer{Users: []UserEntry{}, Next: -1, KeysFileSupported: keysFileSupported(vals)}
	for _, a := range ReadAccounts(e.Etc, e.Now().Unix()/86400) {
		if !a.Login || a.UID < p.FromUID {
			continue
		}
		if len(out.Users) == usersPage {
			out.Next = a.UID
			break
		}
		out.Users = append(out.Users, userEntry(a, vals))
	}
	return out, nil
}
