package linuxssh

import "encoding/json"

// The results of the module's actions (ADR-0102 section 4.4). The agent's sshmgr prints one of these as the data of
// its result line; the server checks it against the same type and keeps it as typed JSON. Nothing here holds private
// key text: a sealed key travels as Enc and CT (the keystore's sealed form), which the server stores as a credential
// and drops from the kept result.

// Setting is one effective sshd setting and the file that sets it ("" for sshd's own default).
type Setting struct {
	Name   string `json:"name"`
	Value  string `json:"value"`
	Source string `json:"source,omitempty"`
}

// MatchBlock is a Match block of the configuration: its criteria and what it sets.
type MatchBlock struct {
	Criteria string    `json:"criteria"`
	Source   string    `json:"source,omitempty"`
	Settings []Setting `json:"settings"`
}

// HostKey is one sshd host key.
type HostKey struct {
	Path        string `json:"path"`
	KeyType     string `json:"keyType"`
	Bits        int    `json:"bits"`
	Fingerprint string `json:"fingerprint"`
	PublicKey   string `json:"publicKey"`
}

// Status is status's result: what sshd is and does on the computer.
type Status struct {
	Version string `json:"version"`
	// Unit is "ssh" or "sshd".
	Unit            string       `json:"unit"`
	Active          bool         `json:"active"`
	SocketActivated bool         `json:"socketActivated"`
	Ports           []int        `json:"ports"`
	ListenAddresses []string     `json:"listenAddresses"`
	Settings        []Setting    `json:"settings"`
	Matches         []MatchBlock `json:"matches"`
	// HardeningKeys are the settings the hardening module's drop-in sets: read-only here.
	HardeningKeys []string  `json:"hardeningKeys"`
	CryptoPolicy  string    `json:"cryptoPolicy,omitempty"`
	SELinux       string    `json:"selinux,omitempty"`
	HostKeys      []HostKey `json:"hostKeys"`
	// OpenChange is the ID of a change the host still holds open (armed or reverting), or "".
	OpenChange string `json:"openChange,omitempty"`
	// CanRevert says the computer can arm a change (systemd, not a container).
	CanRevert bool `json:"canRevert"`
	// ConfigError is what sshd says when it rejects its own configuration (the rest of the status is then empty).
	ConfigError string `json:"configError,omitempty"`
}

// KeyLine is one line of an authorized_keys file. A line that does not parse carries Unparsed and its hash only.
type KeyLine struct {
	ID          string   `json:"id"`
	KeyType     string   `json:"keyType,omitempty"`
	Bits        int      `json:"bits,omitempty"`
	Fingerprint string   `json:"fingerprint,omitempty"`
	Comment     string   `json:"comment,omitempty"`
	Options     []string `json:"options,omitempty"`
	Unparsed    bool     `json:"unparsed,omitempty"`
}

// KeyPair is a private key found in a user's ~/.ssh, described by its public half.
type KeyPair struct {
	Path        string `json:"path"`
	KeyType     string `json:"keyType"`
	Bits        int    `json:"bits"`
	Fingerprint string `json:"fingerprint"`
	PublicKey   string `json:"publicKey"`
	// Encrypted says the private key has a passphrase: it cannot be backed up.
	Encrypted bool `json:"encrypted,omitempty"`
}

// User is a login account.
type User struct {
	Name       string `json:"name"`
	UID        int    `json:"uid"`
	Home       string `json:"home"`
	Shell      string `json:"shell"`
	Admin      bool   `json:"admin"`
	Locked     bool   `json:"locked"`
	Expired    bool   `json:"expired"`
	SSHAllowed bool   `json:"sshAllowed"`
	// KeysFile is the authorized_keys file's path. KeysFileSupported is false when sshd's AuthorizedKeysFile names a
	// place writes refuse (keys_file_unsupported).
	KeysFile          string `json:"keysFile"`
	KeysFileSupported bool   `json:"keysFileSupported"`
	// Problem is the code that kept the account's files from being read (unsafe_permissions, symlink_refused, hard_linked).
	Problem  string    `json:"problem,omitempty"`
	Keys     []KeyLine `json:"keys"`
	KeyPairs []KeyPair `json:"keyPairs"`
}

// Users is users' result, paged by user ID.
type Users struct {
	Users []User `json:"users"`
	// NextFromUID is the fromUid of the next page, or nil.
	NextFromUID *int `json:"nextFromUid"`
}

// Session is one SSH session open now.
type Session struct {
	User   string `json:"user"`
	Remote string `json:"remote"`
	Local  string `json:"local"`
	Port   int    `json:"port"`
}

// Sessions is sessions' result.
type Sessions struct {
	Sessions []Session `json:"sessions"`
}

// GuardAnswer is the answer of one guard of a settings change (ADR-0102 section 4.5).
type GuardAnswer struct {
	// Code is the refusal's code (no_way_in, would_cut_session, port_not_allowed, address_not_here,
	// managed_by_hardening, overridden, sshd_invalid, selinux_port).
	Code    string `json:"code"`
	OK      bool   `json:"ok"`
	Message string `json:"message,omitempty"`
}

// Preview is config_preview's result: what the change would do, from a private copy of the configuration.
type Preview struct {
	Diff    string        `json:"diff"`
	Before  []Setting     `json:"before"`
	After   []Setting     `json:"after"`
	Guards  []GuardAnswer `json:"guards"`
	Allowed bool          `json:"allowed"`
	// SELinuxPort names a port semanage would label; InstallsPackage the package it would install first.
	SELinuxPort     int      `json:"selinuxPort,omitempty"`
	InstallsPackage string   `json:"installsPackage,omitempty"`
	Warnings        []string `json:"warnings,omitempty"`
}

// ChangeState is what the host reports of a change it armed.
type ChangeState struct {
	OpID string `json:"opId"`
	// State is armed, or refused with Reason one of revert_pending, revert_unavailable, probe_failed.
	State    string `json:"state"`
	Reason   string `json:"reason,omitempty"`
	Deadline string `json:"deadline,omitempty"`
	// Probed are the ports the self-check connected to and read the SSH banner on.
	Probed []int `json:"probed,omitempty"`
}

// Applied is the result of an action that opens a change.
type Applied struct {
	Change  ChangeState `json:"change"`
	Summary string      `json:"summary"`
	// Sealed are the keys the change sealed (a regenerated host key).
	Sealed []SealedKey `json:"sealed,omitempty"`
}

// Restarted is service_restart's result.
type Restarted struct {
	Unit    string `json:"unit"`
	Summary string `json:"summary"`
}

// AuthKeyChanged is authkey_add's and authkey_remove's result, as the agent prints it.
type AuthKeyChanged struct {
	Changed     bool            `json:"changed"`
	ID          string          `json:"id,omitempty"`
	Fingerprint string          `json:"fingerprint,omitempty"`
	Type        string          `json:"type,omitempty"`
	Bits        int             `json:"bits,omitempty"`
	Reason      string          `json:"reason,omitempty"`
	Removed     json.RawMessage `json:"removed,omitempty"`
	Warning     string          `json:"warning,omitempty"`
	// NotAllowed says sshd's AllowUsers or AllowGroups keeps the account from signing in, so the key is not yet of use.
	NotAllowed bool `json:"notAllowed,omitempty"`
}

// SealedKey is a private key sealed on the computer to the organization's credential key, as the agent prints it. Enc
// and CT are the sealed form (base64); they are read from the run's output by the result hook and never kept in the
// stored result.
type SealedKey struct {
	Path        string `json:"path"`
	KeyType     string `json:"keyType"`
	Bits        int    `json:"bits,omitempty"`
	Fingerprint string `json:"fingerprint"`
	PublicKey   string `json:"publicKey"`
	// CredentialID is the ID the agent chose for the credential the key is stored as; KeyID the credential key it
	// sealed to (the server refuses a key that is no longer the organization's active one).
	CredentialID string `json:"credentialId"`
	KeyID        string `json:"keyId"`
	Enc          string `json:"enc,omitempty"`
	CT           string `json:"ct,omitempty"`
	// Comment and LinuxUser are the server's own notes on a key (not in the agent's result).
	Comment   string `json:"-"`
	LinuxUser string `json:"-"`
}

// Sealed is the result of an action that seals keys (hostkey_backup, userkey_backup).
type Sealed struct {
	User   string      `json:"user,omitempty"`
	Sealed []SealedKey `json:"sealed"`
	// Skipped are host keys not backed up, by path, with the reason's code.
	Skipped map[string]string `json:"skipped,omitempty"`
}

// Generated is userkey_generate's result.
type Generated struct {
	User        string      `json:"user"`
	Path        string      `json:"path"`
	Type        string      `json:"type"`
	Bits        int         `json:"bits"`
	Fingerprint string      `json:"fingerprint"`
	PublicKey   string      `json:"publicKey"`
	Sealed      []SealedKey `json:"sealed,omitempty"`
	Warning     string      `json:"warning,omitempty"`
}

// Restored is the result of an action that wrote a backed-up key back.
type Restored struct {
	User        string       `json:"user,omitempty"`
	Path        string       `json:"path"`
	Fingerprint string       `json:"fingerprint"`
	Change      *ChangeState `json:"change,omitempty"`
	Warning     string       `json:"warning,omitempty"`
}

// withoutSealed is the stored form of a result that may carry sealed material: the sealed bytes are dropped.
func withoutSealed[T any](strip func(*T)) func(json.RawMessage) (json.RawMessage, error) {
	return func(data json.RawMessage) (json.RawMessage, error) {
		var v T
		if err := decodeStrict(data, &v); err != nil {
			return nil, err
		}
		strip(&v)
		return json.Marshal(v)
	}
}
