package guardian

// Started is what the grant answers (contract section 7.1): the operation's ID, its state and epoch. The runner does the work; Tasks follows it.
type Started struct {
	OpID           string  `json:"opId"`
	JobID          *string `json:"jobId"`
	State          string  `json:"state"`
	Revision       int     `json:"revision"`
	Epoch          int     `json:"epoch"`
	AlreadyStarted bool    `json:"alreadyStarted"`
}

// Guardian is one guardian as a read shows it: public data. A guardian is known by its two thumbprints (upper-case hex); its name is a label
// (a key protector's owner has none). SigningKeyHere and EncryptionKeyHere say whether this host holds that private key; a host opens a key
// protector with the private encryption key of its owner or of one of its guardians.
type Guardian struct {
	Name                 string  `json:"name"`
	SigningThumbprint    string  `json:"signingThumbprint"`
	EncryptionThumbprint string  `json:"encryptionThumbprint"`
	SigningKeyHere       bool    `json:"signingKeyHere"`
	EncryptionKeyHere    bool    `json:"encryptionKeyHere"`
	NotAfter             *string `json:"notAfter"`
}

// Protector is a VM's key protector: its length and SHA-256, its owner and the other guardians it names. Readable is false when the VM has
// none, or the host's HGS client could not read it; Owner is null then. A key protector holds the guardians' certificates, not their names,
// so the Name of its owner and guardians is empty: they are known by their thumbprints, which host_guardians matches with this host's names.
type Protector struct {
	Readable  bool       `json:"readable"`
	Length    int        `json:"length"`
	SHA256    string     `json:"sha256"`
	Owner     *Guardian  `json:"owner"`
	Guardians []Guardian `json:"guardians"`
}

// TPMStatus is vm_tpm_status. NeedsProtector is whether the VM uses its key protector at all (its TPM, its encrypted state or shielding is
// on); the protector is read only then. HostCanOpen and OwnerHere are null when the protector was not read; OwnerHere is whether this host
// holds both of the owner's private keys, which a grant needs.
type TPMStatus struct {
	VMID            string    `json:"vmId"`
	VMName          string    `json:"vmName"`
	Generation      int       `json:"generation"`
	State           string    `json:"state"`
	TPM             bool      `json:"tpm"`
	EncryptState    bool      `json:"encryptState"`
	Shielded        bool      `json:"shielded"`
	NeedsProtector  bool      `json:"needsProtector"`
	ClientAvailable bool      `json:"clientAvailable"`
	Protector       Protector `json:"protector"`
	HostCanOpen     *bool     `json:"hostCanOpen"`
	OwnerHere       *bool     `json:"ownerHere"`
}

// HostGuardian is a guardian of the host's HGS client. Local is whether both of its private keys are here; Exportable is the keys' export
// policy, null without a key: only an exportable one can be sent by the guardian copy (W3-6b), and a copy is imported not exportable;
// ImportedByEasyRMM marks the ones a grant or a copy added.
type HostGuardian struct {
	Guardian
	Local             bool  `json:"local"`
	Exportable        *bool `json:"exportable"`
	ImportedByEasyRMM bool  `json:"importedByEasyRMM"`
}

// HGSClient is the host's HGS client configuration. Mode is "local" (the host's own guardians) or "host_guardian_service"; Attestation is the
// attestation status as snake_case ("passed", "insecure_host_configuration", ...).
type HGSClient struct {
	Mode                   string `json:"mode"`
	Guarded                bool   `json:"guarded"`
	Attestation            string `json:"attestation"`
	KeyProtectionServerURL string `json:"keyProtectionServerUrl"`
	AttestationServerURL   string `json:"attestationServerUrl"`
}

// HostGuardians is host_guardians: at most 100 guardians. Available is false when the host has no HGS client (no vTPM on it).
type HostGuardians struct {
	Available bool           `json:"available"`
	Guardians []HostGuardian `json:"guardians"`
	HGS       *HGSClient     `json:"hgs"`
	Truncated bool           `json:"truncated"`
}

// PublicGuardian is guardian_export_public: the public part of the host's local guardian (Export-HgsGuardian's XML, as base64), its length
// and SHA-256 and its thumbprints. It holds two certificates and their signatures; no private key.
type PublicGuardian struct {
	Name                 string  `json:"name"`
	SigningThumbprint    string  `json:"signingThumbprint"`
	EncryptionThumbprint string  `json:"encryptionThumbprint"`
	NotAfter             *string `json:"notAfter"`
	Metadata             string  `json:"metadata"`
	Length               int     `json:"length"`
	SHA256               string  `json:"sha256"`
}

// Sent is guardian_send: the envelope (base64) of the guardian's two certificates and their private keys, which only the receiving host's
// one-time key opens, with its length and SHA-256, the key's ID and the guardian's thumbprints. The envelope is withheld: the server never
// serves it, audits only its length and SHA-256, and drops it once the import used it or after EnvelopeKeep.
type Sent struct {
	PairOpID             string `json:"pairOpId"`
	SigningThumbprint    string `json:"signingThumbprint"`
	EncryptionThumbprint string `json:"encryptionThumbprint"`
	KeyID                string `json:"keyId"`
	Envelope             string `json:"envelope"`
	EnvelopeLength       int    `json:"envelopeLength"`
	EnvelopeSHA256       string `json:"envelopeSha256"`
}

// Imported is guardian_import: the guardian added under its name, how many certificates were added (none when they were here already),
// whether a key could be exported (never, unless something else put it there), and whether the one-time key was deleted.
type Imported struct {
	OpID                 string `json:"opId"`
	Epoch                int    `json:"epoch"`
	State                string `json:"state"`
	GuardianName         string `json:"guardianName"`
	SigningThumbprint    string `json:"signingThumbprint"`
	EncryptionThumbprint string `json:"encryptionThumbprint"`
	CertificatesAdded    int    `json:"certificatesAdded"`
	Exportable           bool   `json:"exportable"`
	KeyDeleted           bool   `json:"keyDeleted"`
}

// Removed is guardian_remove: the guardian that went, whether a private key of it was here, and how many certificates were removed (a
// certificate another guardian names stays).
type Removed struct {
	Name                 string `json:"name"`
	SigningThumbprint    string `json:"signingThumbprint"`
	EncryptionThumbprint string `json:"encryptionThumbprint"`
	KeysDeleted          bool   `json:"keysDeleted"`
	CertificatesRemoved  int    `json:"certificatesRemoved"`
}
