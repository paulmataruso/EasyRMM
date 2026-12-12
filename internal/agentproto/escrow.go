package agentproto

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"regexp"
	"time"
)

// Recovery-key escrow (ADR-0081). The server hands an agent its
// organization's escrow public key in a heartbeat answer, signed with the job
// key (ADR-0057); the agent reads its BitLocker recovery passwords itself,
// seals each to that key and uploads the record on a route of its own. The
// server stores the record and has the keystore check it; it never holds a
// plaintext key.

// Escrow routes, signed with the device key like every agent request.
const (
	// PathEscrowVolumes receives the volumes and recovery-password
	// protectors the agent found: IDs only, never a password.
	PathEscrowVolumes = "/api/agent/v1/escrow/volumes"
	// PathEscrow receives one sealed record.
	PathEscrow = "/api/agent/v1/escrow"
	// MaxEscrowBody is the largest record the server reads (ADR-0081).
	MaxEscrowBody = 2 << 10
	// MaxEscrowVolumesBody is the largest volume report the server reads.
	MaxEscrowVolumesBody = 16 << 10
)

// CapEscrow is announced in HeartbeatRequest.Caps by an agent that can escrow
// recovery keys; the server sends the escrow key only to such agents.
const CapEscrow = "escrow.v1"

// EscrowKeyPayloadVersion is the version of EscrowKeyPayload.
const EscrowKeyPayloadVersion = 1

// EscrowKeyValid is how long a signed escrow key stays valid; the heartbeat
// carries a fresh one each time.
const EscrowKeyValid = 24 * time.Hour

// Limits on an escrow upload.
const (
	MaxEscrowVolumes    = 32
	MaxEscrowProtectors = 16
	escrowIDLen         = 128
)

// Kinds of escrowed key.
const (
	EscrowBitLocker = "bitlocker"
	// EscrowLUKS is a passphrase the agent added to a LUKS volume's key slots
	// (ADR-0081 section 5) and sealed.
	EscrowLUKS = "luks"
)

// What the agent found of a LUKS volume (EscrowVolume.State).
const (
	// LUKSEscrowable: the agent can unlock the volume by itself (a key file in
	// /etc/crypttab or a TPM2 token) and so add a key slot of its own.
	LUKSEscrowable = "escrowable"
	// LUKSCannotEscrow: only a passphrase unlocks it, or it is LUKS1 (which
	// has no token to mark a slot as EasyRMM's).
	LUKSCannotEscrow = "cannot_escrow"
	// LUKSManagedElsewhere: Clevis or a distribution's own TPM scheme manages
	// it; EasyRMM never rewrites it.
	LUKSManagedElsewhere = "managed_elsewhere"
)

// Escrow record states, as the server and agent name them.
const (
	EscrowMissing    = "missing"
	EscrowPending    = "pending"
	EscrowVerified   = "verified"
	EscrowStale      = "stale"
	EscrowConflict   = "conflict"
	EscrowSuperseded = "superseded"
)

// EscrowKeyPayload gives one device's agent its organization's escrow key.
type EscrowKeyPayload struct {
	V        int    `json:"v"`
	DeviceID string `json:"deviceId"`
	OrgID    string `json:"orgId"`
	// KeyID is the escrow key's ID; the agent binds it into every record.
	KeyID string `json:"keyId"`
	// KeyVersion rises with each new key of the organization. The agent keeps
	// the newest it has verified and never goes back.
	KeyVersion int `json:"keyVersion"`
	// PublicKey is the HPKE X25519 public key, base64 (standard, padded).
	PublicKey string    `json:"publicKey"`
	IssuedAt  time.Time `json:"issuedAt"`
	ExpiresAt time.Time `json:"expiresAt"`
}

// SignedEscrowKey is an EscrowKeyPayload with the server's signature.
type SignedEscrowKey struct {
	// Payload is the EscrowKeyPayload JSON, base64 (standard, padded).
	Payload string `json:"payload"`
	// Signature is the Ed25519 signature, base64 (standard, padded).
	Signature string `json:"signature"`
}

// The context of the signature (ADR-0081): a signature made for another
// instruction never verifies as an escrow key.
const escrowKeySigContext = "easyrmm-escrow-key-v1\n"

// Errors from VerifyEscrowKey.
var (
	ErrEscrowKeySignature = errors.New("agentproto: the escrow key's signature does not verify with the server key this agent trusts")
	ErrEscrowKeyMalformed = errors.New("agentproto: the escrow key is malformed")
	ErrEscrowKeyDevice    = errors.New("agentproto: the escrow key is for another device")
	ErrEscrowKeyExpired   = errors.New("agentproto: the escrow key has expired")
)

// SignEscrowKey signs an escrow key instruction with the server's job key.
func SignEscrowKey(key ed25519.PrivateKey, p EscrowKeyPayload) (SignedEscrowKey, error) {
	b, err := json.Marshal(p)
	if err != nil {
		return SignedEscrowKey{}, err
	}
	sig := ed25519.Sign(key, append([]byte(escrowKeySigContext), b...))
	return SignedEscrowKey{Payload: base64.StdEncoding.EncodeToString(b), Signature: base64.StdEncoding.EncodeToString(sig)}, nil
}

// VerifyEscrowKey checks a signed escrow key with the pinned server key and
// returns its payload and the decoded public key. It refuses another
// device's and an expired instruction.
func VerifyEscrowKey[K KeyArg](key K, s SignedEscrowKey, deviceID string, now time.Time) (EscrowKeyPayload, []byte, error) {
	b, err := base64.StdEncoding.DecodeString(s.Payload)
	if err != nil {
		return EscrowKeyPayload{}, nil, ErrEscrowKeyMalformed
	}
	sig, err := base64.StdEncoding.DecodeString(s.Signature)
	if err != nil || !keysOf(key).verify(append([]byte(escrowKeySigContext), b...), sig) {
		return EscrowKeyPayload{}, nil, ErrEscrowKeySignature
	}
	var p EscrowKeyPayload
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&p); err != nil {
		return p, nil, ErrEscrowKeyMalformed
	}
	pub, err := base64.StdEncoding.DecodeString(p.PublicKey)
	switch {
	case p.V != EscrowKeyPayloadVersion || p.KeyVersion < 1 || err != nil || len(pub) != 32 ||
		!validEscrowID(p.KeyID) || !validEscrowID(p.OrgID) || p.ExpiresAt.IsZero():
		return p, nil, ErrEscrowKeyMalformed
	case p.DeviceID != deviceID:
		return p, nil, ErrEscrowKeyDevice
	case !now.Before(p.ExpiresAt):
		return p, nil, ErrEscrowKeyExpired
	}
	return p, pub, nil
}

var escrowIDPattern = regexp.MustCompile(`^[A-Za-z0-9{}\-_.:\\? /]{1,128}$`)

func validEscrowID(s string) bool { return escrowIDPattern.MatchString(s) }

// EscrowProtector is a BitLocker recovery-password protector or a LUKS key slot
// of EasyRMM's. Only its ID is reported, and for a slot the hash of its header
// area (hex SHA-256), which says whether it still is what was escrowed.
type EscrowProtector struct {
	ID   string `json:"id"`
	Hash string `json:"hash,omitempty"`
}

// EscrowVolume is a volume the agent found with BitLocker on it.
type EscrowVolume struct {
	// ID is the volume's stable ID (its device ID path).
	ID    string `json:"id"`
	Mount string `json:"mount,omitempty"`
	// Status is BitLocker's conversion status in words: "encrypted",
	// "encrypting", "decrypted", ...
	Status string `json:"status"`
	// Protectors are the volume's numerical-password protectors, or the key
	// slots of its EasyRMM tokens.
	Protectors []EscrowProtector `json:"protectors"`
	// State and Reason are a LUKS volume's verdict (LUKSEscrowable and the
	// others) and, for the others, why in words.
	State  string `json:"state,omitempty"`
	Reason string `json:"reason,omitempty"`
	// Method is the encryption method in words ("XTS-AES 256"), Protection
	// "on" or "off" (BitLocker suspended) and Kinds the types of the
	// protectors the volume has ("tpm", "tpm_pin", "recovery_password", ...).
	// BitLocker only; they feed the fleet encryption report and hold no key.
	Method     string   `json:"method,omitempty"`
	Protection string   `json:"protection,omitempty"`
	Kinds      []string `json:"kinds,omitempty"`
}

// EscrowVolumesReport is what the agent sends to PathEscrowVolumes: the
// volumes of one kind, BitLocker when Kind is empty.
type EscrowVolumesReport struct {
	Kind    string         `json:"kind,omitempty"`
	Volumes []EscrowVolume `json:"volumes"`
}

// KindOrDefault is the report's kind.
func (r EscrowVolumesReport) KindOrDefault() string {
	if r.Kind == "" {
		return EscrowBitLocker
	}
	return r.Kind
}

// Check refuses a report that is oversized or has an ID that is not one.
func (r EscrowVolumesReport) Check() error {
	kind := r.KindOrDefault()
	if kind != EscrowBitLocker && kind != EscrowLUKS {
		return errors.New("an unknown kind")
	}
	if len(r.Volumes) > MaxEscrowVolumes {
		return errors.New("too many volumes")
	}
	for _, v := range r.Volumes {
		if !validEscrowID(v.ID) || len(v.Mount) > 64 || len(v.Status) > 32 || len(v.Protectors) > MaxEscrowProtectors || len(v.Reason) > 200 || len(v.Method) > 32 || len(v.Protection) > 8 || len(v.Kinds) > 16 || kindsTooLong(v.Kinds) {
			return errors.New("a volume is not valid")
		}
		switch v.State {
		case "":
		case LUKSEscrowable, LUKSCannotEscrow, LUKSManagedElsewhere:
			if kind != EscrowLUKS {
				return errors.New("a volume state is for LUKS only")
			}
		default:
			return errors.New("a volume state is not valid")
		}
		if kind == EscrowLUKS && v.State == "" {
			return errors.New("a LUKS volume needs a state")
		}
		for _, p := range v.Protectors {
			if !validEscrowID(p.ID) || (p.Hash != "" && !validSlotHash(p.Hash)) {
				return errors.New("a protector is not valid")
			}
		}
	}
	return nil
}

func kindsTooLong(ks []string) bool {
	for _, k := range ks {
		if len(k) > 32 {
			return true
		}
	}
	return false
}

var slotHashPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

func validSlotHash(s string) bool { return slotHashPattern.MatchString(s) }

// EscrowNeed names a protector whose escrow the server wants (again). For a
// LUKS volume ProtectorID is empty: the agent makes a new key slot, and
// Replace names the slots of EasyRMM's whose escrow went stale, which the agent
// removes once the new one is confirmed (never the last slot).
type EscrowNeed struct {
	VolumeID    string   `json:"volumeId"`
	ProtectorID string   `json:"protectorId"`
	Replace     []string `json:"replace,omitempty"`
	// Rotating asks for a rotation after a read (ADR-0081 section 5), for
	// BitLocker: add a new recovery password, escrow it and, once the server
	// has verified it, remove the protector named here. Never before.
	Rotating string `json:"rotating,omitempty"`
	// Remove names protectors to remove because a verified record of
	// Successor, which is on the volume, replaces them: the server's word
	// that the new key is escrowed and verified. The agent still checks the
	// successor is on the volume and that it never removes the last way in.
	Remove    []string `json:"remove,omitempty"`
	Successor string   `json:"successor,omitempty"`
}

// Check validates the identifiers of a need before the agent acts on them.
func (n EscrowNeed) Check() error {
	if !validEscrowID(n.VolumeID) || (n.ProtectorID != "" && !validEscrowID(n.ProtectorID)) ||
		(n.Rotating != "" && !validEscrowID(n.Rotating)) || (n.Successor != "" && !validEscrowID(n.Successor)) ||
		len(n.Replace) > MaxEscrowProtectors || len(n.Remove) > MaxEscrowProtectors {
		return errors.New("a need is not valid")
	}
	for _, id := range append(append([]string{}, n.Replace...), n.Remove...) {
		if !validEscrowID(id) {
			return errors.New("a need is not valid")
		}
	}
	if len(n.Remove) > 0 && n.Successor == "" {
		return errors.New("a removal names its successor")
	}
	return nil
}

// EscrowVolumesAnswer is the server's answer: what to escrow now.
type EscrowVolumesAnswer struct {
	Need []EscrowNeed `json:"need"`
	// Watch says a rotation of this device is under way: report again after
	// ten minutes instead of an hour, so that its steps follow each other.
	Watch bool `json:"watch,omitempty"`
}

// EscrowRecord is one sealed recovery key (PathEscrow).
type EscrowRecord struct {
	VolumeID    string `json:"volumeId"`
	ProtectorID string `json:"protectorId"`
	Kind        string `json:"kind"`
	// KeyID is the escrow key it was sealed to.
	KeyID string `json:"keyId"`
	// Enc is the HPKE encapsulated key and Ciphertext the sealed secret,
	// both base64 (standard, padded).
	Enc        string `json:"enc"`
	Ciphertext string `json:"ciphertext"`
	// Fingerprint is the 16-byte fingerprint, hex.
	Fingerprint string `json:"fingerprint"`
	// SlotHash is, for a LUKS key slot, the hash of its header area when the
	// key was made (hex SHA-256).
	SlotHash string `json:"slotHash,omitempty"`
}

// Check refuses a record with a field that is not one.
func (r EscrowRecord) Check() error {
	if !validEscrowID(r.VolumeID) || !validEscrowID(r.ProtectorID) || !validEscrowID(r.KeyID) || (r.Kind != EscrowBitLocker && r.Kind != EscrowLUKS) {
		return errors.New("an identifier is not valid")
	}
	enc, err := base64.StdEncoding.DecodeString(r.Enc)
	if err != nil || len(enc) != 32 {
		return errors.New("enc is not valid")
	}
	ct, err := base64.StdEncoding.DecodeString(r.Ciphertext)
	if err != nil || len(ct) == 0 || len(ct) > 512 {
		return errors.New("ciphertext is not valid")
	}
	if len(r.Fingerprint) != 32 {
		return errors.New("fingerprint is not valid")
	}
	if (r.Kind == EscrowLUKS) != (r.SlotHash != "") || (r.SlotHash != "" && !validSlotHash(r.SlotHash)) {
		return errors.New("slot hash is not valid")
	}
	return nil
}

// EscrowAnswer is the server's answer to an upload.
type EscrowAnswer struct {
	// State is the record's state: pending, verified, stale or conflict.
	State string `json:"state"`
	// Again says the agent must read, seal and send the record again: it did
	// not match what the keystore computed.
	Again bool `json:"again,omitempty"`
}
