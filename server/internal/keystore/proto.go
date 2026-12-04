// Package keystore is the main server's side of the keystore (ADR-0081): the
// socket client, the wire protocol it shares with the keystore process, the
// escrow service and the per-volume escrow state. It holds no key. Every
// wrap, unwrap and check happens in the keystore process
// (server/internal/keystored), which has no network and no database; the
// server passes it wrapped values and gets back public keys, wrapped keys
// and the words "match" or "mismatch".
package keystore

import "time"

// Operations the service socket (server container) accepts.
const (
	OpStatus       = "status"
	OpCreateOrgKey = "create_org_key"
	OpVerifyEscrow = "verify_escrow"
	// OpReadEscrow returns one record's plaintext (ADR-0081 section 7): the
	// only operation that does, counted per organization and in total inside
	// the keystore and written to its log before the answer leaves.
	OpReadEscrow = "read_escrow"
	// OpReadCredential returns one stored credential's secret (ADR-0066,
	// slice 7): a record sealed to the organization's credential key, which
	// is a key pair of its own, separate from the one that opens recovery
	// keys. Counted apart from recovery-key reads, with limits of its own,
	// and written to the keystore's log before the answer leaves.
	OpReadCredential = "read_credential" //nolint:gosec // an operation name, not a credential
	// OpLog returns the keystore's own log from a sequence number on, for
	// the server's hourly reconciliation.
	OpLog = "log"
	// OpRewrapOrgKey moves an organization's wrapped private key from the
	// KEK version that wraps it to the primary version, inside the keystore
	// (ADR-0081 section 10). The private key never leaves; only the new
	// wrapped form comes back.
	OpRewrapOrgKey = "rewrap_org_key"
	// OpResealEscrow opens an escrow record under the organization's old key
	// and seals it to its new one inside the keystore, with no plaintext
	// leaving it (ADR-0081 section 10, organization key rotation).
	OpResealEscrow = "reseal_escrow"
	// OpResealCredential opens a credential's record under the organization's
	// old credential key and seals it to the new one inside the keystore
	// (ADR-0066 slice 7, rotating the credential key). Only ciphertext leaves.
	OpResealCredential = "reseal_credential" //nolint:gosec // an operation name, not a credential
	// OpExportCredentials opens a batch of credential records and returns each
	// again sealed under a key made from a passphrase the person chose: the
	// keystore's encrypted export, the only way a customer's credentials leave
	// as a file (ADR-0066, offboarding). Counted record by record against its
	// own limits and written to the keystore's log, as a read is.
	OpExportCredentials = "export_credentials" //nolint:gosec // an operation name, not a credential
	// OpImportCredentials opens a batch of records of such an export with the
	// passphrase and seals each secret to the organization's credential key,
	// so a secret never leaves the keystore in the clear on the way back in.
	OpImportCredentials = "import_credentials" //nolint:gosec // an operation name, not a credential
)

// Formats of the credential export file.
const CredentialExportFormat = "easyrmm-credentials-export-v1" //nolint:gosec // a format name, not a credential

// CredRecord is one credential in a batch of the export or the import.
type CredRecord struct {
	ID string `json:"id"`
	// KeyID is the credential key a record is sealed to (export).
	KeyID string `json:"keyId,omitempty"`
	// Enc and Ciphertext are the record's HPKE seal (export), or the seal the
	// keystore made for the target key (import's answer).
	Enc        []byte `json:"enc,omitempty"`
	Ciphertext []byte `json:"ciphertext,omitempty"`
	// Meta is the record's non-secret fields as JSON (export). It is sealed
	// with the secret so that the file reveals nothing without the passphrase.
	Meta []byte `json:"meta,omitempty"`
	// Sealed is the record under the passphrase's key: the export's answer
	// and the import's input.
	Sealed []byte `json:"sealed,omitempty"`
	// NewID is the ID the credential takes on import when it is not the one
	// in the file, since another organization already holds that one.
	NewID string `json:"newId,omitempty"`
}

// OpDestroyVersion is the log's name for destroying an old KEK version (the
// console asks with OpWebDestroyVersion).
const OpDestroyVersion = "destroy_version"

// Console operations: the server relays them from the HTTP API to the service
// socket, so that the keystore is set up, opened and kept from the console
// with no command at the host (ADR-0081, amended 2026-11-30). The server asks
// for the platform's settings permission and a step-up and audits each; the
// keystore refuses them all when it runs with console setup turned off, names
// a bundle by its version and never by a path, and counts wrong passphrases
// and codes.
const (
	OpWebInit           = "web_init"
	OpWebUnseal         = "web_unseal"
	OpWebVerifyRecovery = "web_verify_recovery" //nolint:gosec // Not a credential.
	// OpWebBundle returns a KEK version's recovery bundle, to download. A
	// bundle opens nothing without the recovery code.
	OpWebBundle = "web_bundle"
	// OpWebReset makes a keystore whose recovery was never proved
	// uninitialised again: nothing can have been wrapped by it.
	OpWebReset = "web_reset"
	// OpWebNewVersion makes the next KEK version (OpNewVersion).
	OpWebNewVersion = "web_new_version"
	// OpWebDestroyVersion destroys an old KEK version: Version and the
	// recovery Code. The server has checked that no key still uses it.
	OpWebDestroyVersion = "web_destroy_version" //nolint:gosec // an operation name, not a credential
	// OpWebRecoveryFile returns everything a restore needs but the recovery
	// code: the recovery salt and every KEK version's bundle.
	OpWebRecoveryFile = "web_recovery_file"
	// OpWebRestore gives a keystore that was never set up, or one that cannot
	// open, its KEK versions back from a recovery file and the code (OpRestore).
	OpWebRestore = "web_restore"
	// OpWebRestoreLost brings back KEK versions a partial restore left out,
	// into the open keystore, from a recovery file and the code.
	OpWebRestoreLost = "web_restore_lost"
	// OpWebChangeProtection seals every KEK version again under another
	// protection (tpm, passphrase or file) on a keystore that is open, with
	// no restore. A passphrase keystore is given its current passphrase.
	OpWebChangeProtection = "web_change_protection" //nolint:gosec // an operation name, not a credential
	// OpWebConfirm makes a pending KEK version active on the operator's word
	// that the recovery code and the bundle are saved, with no code typed:
	// the keystore proved at setup that the code opens the bundle, and the
	// bundle was downloaded.
	OpWebConfirm = "web_confirm_recovery" //nolint:gosec // Not a credential.
)

// Operations only the admin socket accepts: it exists inside the keystore
// container, so only a person at the host (docker compose exec) reaches it.
const (
	OpInit           = "init"
	OpUnseal         = "unseal"
	OpVerifyRecovery = "verify_recovery"
	OpNewVersion     = "new_version"
	// OpRestore restores the keystore from its recovery bundles and code.
	OpRestore = "restore"
)

// Error codes in Response.Code.
const (
	CodeUninitialised = "uninitialised"
	CodeSealed        = "sealed"
	CodeNotVerified   = "recovery_not_verified"
	CodeVersionLost   = "kek_version_missing"
	CodeTPMPolicy     = "tpm_policy_changed"
	CodeBadRequest    = "bad_request"
	CodeDenied        = "denied"
	CodeRefused       = "refused"
	// CodeConsoleOff: the keystore runs with console setup turned off, so
	// the console operations are at the host only.
	CodeConsoleOff = "console_setup_off"
	// CodeLimit: the keystore's own limit on plaintext-returning calls.
	CodeLimit = "rate_limited"
	// CodeLogBroken: the keystore\'s own log does not verify, so it returns no
	// key and cannot be reconciled.
	CodeLogBroken = "log_broken"
	CodeInternal  = "internal"
)

// Formats of the files a restore reads: one KEK version's recovery bundle,
// and the recovery file, which is every version's bundle with the recovery
// salt (and, where the console's operator chose one file to keep, the code).
const (
	BundleFormat       = "easyrmm-kek-bundle-v1"
	RecoveryFileFormat = "easyrmm-keystore-recovery-file-v1"
)

// Escrow check results.
const (
	Match    = "match"
	Mismatch = "mismatch"
)

// Modes of protecting the KEK on the host (ADR-0081, section 2).
const (
	ModeTPM        = "tpm"
	ModePassphrase = "passphrase"
	ModeFile       = "file"
)

// States of the keystore as a whole.
const (
	StateUninitialised = "uninitialised"
	StateSealed        = "sealed"
	StateUnsealed      = "unsealed"
	// StateUnavailable is the server's own word, for a keystore it cannot
	// reach.
	StateUnavailable = "unavailable"
)

// EscrowContext names what a record belongs to (escrowcrypto.Context).
type EscrowContext struct {
	Org       string `json:"org"`
	Device    string `json:"device"`
	Volume    string `json:"volume"`
	Protector string `json:"protector"`
	OrgKey    string `json:"orgKey"`
	// Kind is the record's kind ("bitlocker", or "luks"); it travels as the
	// request's own field, not in the record's context.
	Kind string `json:"-"`
}

func (c EscrowContext) kindOrDefault() string {
	if c.Kind == "" {
		return "bitlocker"
	}
	return c.Kind
}

// Request is one call. Fields are used by the operation that names them.
type Request struct {
	Op string `json:"op"`
	// ID is the caller's request ID, for the keystore's own record.
	ID string `json:"id,omitempty"`

	// create_org_key
	Org     string `json:"org,omitempty"`
	KeyID   string `json:"keyId,omitempty"`
	Purpose string `json:"purpose,omitempty"`

	// verify_escrow
	WrappedPrivate string         `json:"wrappedPrivate,omitempty"`
	Context        *EscrowContext `json:"context,omitempty"`
	Enc            []byte         `json:"enc,omitempty"`
	Ciphertext     []byte         `json:"ciphertext,omitempty"`
	Fingerprint    []byte         `json:"fingerprint,omitempty"`
	Kind           string         `json:"kind,omitempty"`

	// read_escrow: the escrow record's ID, for the keystore's log.
	Record string `json:"record,omitempty"`

	// reseal_escrow: the organization's new escrow key, as its wrapped private
	// half (the keystore derives the recipient from it; a caller cannot name one). Context names the
	// old key (the one WrappedPrivate is); NewContext differs from it in
	// the key's ID only.
	NewWrapped string         `json:"newWrapped,omitempty"`
	NewContext *EscrowContext `json:"newContext,omitempty"`

	// export_credentials, import_credentials: the batch, the keys the records
	// are sealed to by ID (wrapped), the export's salt and its number in the
	// run (the first is 1). An import names the key to seal to in
	// WrappedPrivate and KeyID.
	Records []CredRecord      `json:"records,omitempty"`
	Keys    map[string]string `json:"keys,omitempty"`
	Salt    []byte            `json:"salt,omitempty"`
	Batch   int               `json:"batch,omitempty"`

	// log
	Since int64 `json:"since,omitempty"`
	Limit int   `json:"limit,omitempty"`

	// Admin operations. Secrets are byte slices so the keystore can zero
	// them; the admin socket is reached only from inside the container.
	Mode       string `json:"mode,omitempty"`
	Passphrase []byte `json:"passphrase,omitempty"`
	// Current is the passphrase now in force, for a change of protection.
	Current []byte `json:"current,omitempty"`
	Code    []byte `json:"code,omitempty"`
	Bundle  string `json:"bundle,omitempty"`
	// Version names a KEK version to the console operations, which take no
	// path.
	Version int `json:"version,omitempty"`
	// File is a recovery file's contents, for a restore.
	File []byte `json:"file,omitempty"`
	// Versions and Partial narrow a host restore to some KEK versions.
	Versions []int `json:"versions,omitempty"`
	Partial  bool  `json:"partial,omitempty"`
}

// Response is the answer.
type Response struct {
	OK    bool   `json:"ok"`
	Code  string `json:"code,omitempty"`
	Error string `json:"error,omitempty"`

	Status *Status `json:"status,omitempty"`

	// create_org_key
	PublicKey      []byte `json:"publicKey,omitempty"`
	WrappedPrivate string `json:"wrappedPrivate,omitempty"`
	KEKVersion     int    `json:"kekVersion,omitempty"`

	// verify_escrow: Match or Mismatch, nothing else.
	Result string `json:"result,omitempty"`

	// reseal_escrow: the record sealed to the new key (ciphertext only).
	Enc        []byte `json:"enc,omitempty"`
	Ciphertext []byte `json:"ciphertext,omitempty"`

	// read_escrow: the BitLocker recovery password, normalized. The only
	// plaintext the keystore ever returns; both sides zero it after use.
	Plaintext []byte `json:"plaintext,omitempty"`

	// export_credentials and import_credentials: the batch, in the order sent.
	Records []CredRecord `json:"records,omitempty"`

	// log
	Entries []LogEntry `json:"entries,omitempty"`
	// LogPrev is the hash of the entry before the first returned.
	LogPrev string `json:"logPrev,omitempty"`

	// init
	RecoveryCode string `json:"recoveryCode,omitempty"`
	BundlePath   string `json:"bundlePath,omitempty"`
	Version      int    `json:"version,omitempty"`

	// web_bundle: the recovery bundle file's bytes.
	Bundle []byte `json:"bundle,omitempty"`
	// web_recovery_file: the recovery file, without the code.
	File []byte `json:"file,omitempty"`
}

// KEKVersion is the metadata of one KEK version; no key material.
type KEKVersion struct {
	Version    int    `json:"version"`
	CheckValue string `json:"checkValue"`
	Mode       string `json:"mode"`
	// State is "active" or "pending" (made, its recovery not proved yet).
	State string `json:"state"`
	// Open says whether the version is unsealed in this process.
	Open               bool       `json:"open"`
	CreatedAt          time.Time  `json:"createdAt"`
	RecoveryVerifiedAt *time.Time `json:"recoveryVerifiedAt,omitempty"`
	// Proof says how the recovery was proved: ProofCode (the recovery code
	// was typed back) or ProofSelfCheck (the keystore opened the bundle with
	// the code itself when it made it, and the operator confirmed).
	Proof string `json:"proof,omitempty"`
	// CanConfirm says the version can be made active without the code typed,
	// once its bundle was downloaded (BundleTakenAt).
	CanConfirm    bool       `json:"canConfirm"`
	BundleTakenAt *time.Time `json:"bundleTakenAt,omitempty"`
}

// How a KEK version's recovery was proved.
const (
	ProofCode      = "code"
	ProofSelfCheck = "self_check"
)

// Status is what the keystore says of itself.
type Status struct {
	State string `json:"state"`
	Mode  string `json:"mode,omitempty"`
	// Primary is the version that wraps new keys; 0 while none has its
	// recovery verified.
	Primary  int          `json:"primary"`
	Versions []KEKVersion `json:"versions"`
	// Destroyed are the versions destroyed on purpose, with when.
	Destroyed []DestroyedVersion `json:"destroyed,omitempty"`
	// RecoveryVerified says the primary version's recovery was proved.
	RecoveryVerified bool `json:"recoveryVerified"`
	// Detail is the reason in words when the state is not unsealed, such as
	// "TPM policy changed".
	Detail string `json:"detail,omitempty"`
	// SealedAt is when a sealed keystore started waiting for an unseal.
	SealedSince *time.Time `json:"sealedSince,omitempty"`
	// TPMAvailable says the keystore sees a TPM, so TPM mode can be chosen.
	TPMAvailable bool `json:"tpmAvailable"`
	// ConsoleSetup says the keystore takes the console operations; false
	// where EASYRMM_KEYSTORE_CONSOLE_SETUP=off keeps them at the host.
	ConsoleSetup bool `json:"consoleSetup"`
	// LostVersions lists KEK versions a partial restore left out: what they
	// wrapped cannot be read until a restore brings them.
	LostVersions []int `json:"lostVersions,omitempty"`
}

// MaxMessage bounds one request or answer on either socket.
const MaxMessage = 64 << 10

// Limits on plaintext-returning calls inside the keystore (ADR-0081 section
// 7): they hold even when the server's own are skipped.
const (
	OrgReadsPerHour   = 10
	OrgReadsPerDay    = 50
	TotalReadsPerHour = 30
)

// DestroyedVersion is a KEK version that was destroyed on purpose.
type DestroyedVersion struct {
	Version     int       `json:"version"`
	DestroyedAt time.Time `json:"destroyedAt"`
}
