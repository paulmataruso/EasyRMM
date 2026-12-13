//go:build linux

package sshmgr

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
)

// Sealing (ADR-0102). A private key leaves this computer only sealed to the
// organization's credential key (HPKE, the public half only), bound to the
// organization, the credential ID the agent picks and the key's ID. Only the
// keystore, when it is open, can read it back. The server adds the key as the
// server-only parameter _credentialKey inside the signed parameters.

// CredentialKey is the organization's active credential key as the server
// injects it.
type CredentialKey struct {
	// ID is the key's ID (a UUID).
	ID string `json:"id"`
	// Org is the organization's ID (a UUID), part of what a record is bound to.
	Org string `json:"org"`
	// PublicKey is the 32-byte X25519 public key, base64.
	PublicKey string `json:"publicKey"`
}

// Sealed is one sealed private key as the result carries it.
type Sealed struct {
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

// Sealer seals private keys to one credential key.
type Sealer struct {
	key CredentialKey
	pub []byte
}

// NewSealer checks the server's key. A missing key means the action cannot
// back anything up: the keystore is not ready to seal.
func NewSealer(k *CredentialKey) (*Sealer, error) {
	if k == nil {
		return nil, Fail("keystore_required", "Keys cannot be backed up: the keystore has no key for this organization yet.")
	}
	pub, err := base64.StdEncoding.DecodeString(k.PublicKey)
	if err != nil || len(pub) != escrowcrypto.EncSize || !validUUID(k.ID) || !validUUID(k.Org) {
		return nil, Fail("bad_params", "The sealing key is not valid.")
	}
	return &Sealer{key: *k, pub: pub}, nil
}

func validUUID(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i, c := range s {
		switch {
		case i == 8 || i == 13 || i == 18 || i == 23:
			if c != '-' {
				return false
			}
		case (c < '0' || c > '9') && (c < 'a' || c > 'f') && (c < 'A' || c > 'F'):
			return false
		}
	}
	return true
}

func newUUID() string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	h := hex.EncodeToString(b[:])
	return fmt.Sprintf("%s-%s-%s-%s-%s", h[0:8], h[8:12], h[12:16], h[16:20], h[20:])
}

// sealContext is the record's binding. It mirrors the server's
// credentialContext: org, "credential", credential ID, "secret", key ID.
func sealContext(org, credential, keyID string) escrowcrypto.Context {
	return escrowcrypto.Context{Org: org, Device: "credential", Volume: credential, Protector: "secret", OrgKey: keyID}
}

// Seal seals one private key (OpenSSH PEM text). The caller wipes private.
func (s *Sealer) Seal(path string, private []byte, pub ssh.PublicKey) (Sealed, error) {
	cred := newUUID()
	enc, ct, err := escrowcrypto.SealRaw(s.pub, sealContext(s.key.Org, cred, s.key.ID).Info(), private)
	if err != nil {
		return Sealed{}, Fail("seal_failed", "The key could not be sealed.")
	}
	return Sealed{
		Path: clean(path, 300), KeyType: shortType(pub.Type()), Bits: keyBits(pub),
		Fingerprint: ssh.FingerprintSHA256(pub), PublicKey: string(trimNL(ssh.MarshalAuthorizedKey(pub))),
		CredentialID: cred, KeyID: s.key.ID,
		Enc: base64.StdEncoding.EncodeToString(enc), CT: base64.StdEncoding.EncodeToString(ct),
	}, nil
}

func trimNL(b []byte) []byte {
	for len(b) > 0 && (b[len(b)-1] == '\n' || b[len(b)-1] == '\r') {
		b = b[:len(b)-1]
	}
	return b
}

// Secret is a value that must not reach a log: it prints as "(secret)" in
// every form and can be wiped.
type Secret []byte

// UnmarshalJSON takes a JSON string.
func (s *Secret) UnmarshalJSON(b []byte) error {
	var str string
	if err := json.Unmarshal(b, &str); err != nil {
		return err
	}
	*s = append((*s)[:0], str...)
	return nil
}

// MarshalJSON never writes the value.
func (Secret) MarshalJSON() ([]byte, error) { return []byte(`"(secret)"`), nil }

// String never shows the value.
func (Secret) String() string { return "(secret)" }

// GoString never shows the value.
func (Secret) GoString() string { return "(secret)" }

// Wipe overwrites the value.
func (s Secret) Wipe() { clear(s) }
