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

// HostGuardian is a guardian of the host's HGS client. Local is whether both of its private keys are here; Exportable is the key's export
// policy (read, never used: nothing exports a key here), null without a key; ImportedByEasyRMM marks the ones a grant added.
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
