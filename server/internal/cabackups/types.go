// Package cabackups is the server side of backing up and restoring a Windows certificate authority (ADR-0103, package
// C2): the per-CA policy and its schedule, the backups and where their parts are kept, the password of a key-bearing
// backup (a keystore credential of kind ca_backup), verification, the one-use download link, the two-person rule, the
// restore in place and its journal, and the alerts.
//
// The scripts that run on the CA's computer are package C1's (winmod/certauth/cabackup). This package asks for them
// through Jobs and learns what they did through OnResult. The contract between the two is the Go types below
// (BackupResult, VerifyResult, RestoreStatus and the parameters the server builds); a script that does not fit them
// fails its run, and nothing is stored.
//
// What never happens here: a plain-text password anywhere (the computer seals it to the organization's key, the keystore
// opens it for a verify or a person's reveal, and no log, job output or audit row holds it); a call for a computer that
// is not the one the backup or policy belongs to; an automatic action for an organization outside the development
// scope.
package cabackups

import (
	"encoding/json"
	"time"

	"github.com/google/uuid"
)

// The actions of the certificate authority module (C1 declares them).
const (
	ActionBackup       = "certificate_authority.backup"
	ActionVerify       = "certificate_authority.backup_verify"
	ActionVerifyKey    = "certificate_authority.backup_verify_key"
	ActionRestore      = "certificate_authority.restore"
	ActionRestoreState = "certificate_authority.restore_status"
)

// Server-only parameters (the "_" rule): added by the server, refused from a caller.
const (
	// ParamCredentialKey is {id, publicKey}: the organization's credential key, to which the computer seals the password.
	ParamCredentialKey = "_credentialKey" //nolint:gosec // the name of a parameter, not a credential
	// ParamKnownRevocations is the list of revocations EasyRMM itself made since the backup ([]KnownRevocation).
	ParamKnownRevocations = "_knownRevocations"
	// ParamParts is the list of parts the backup holds ([]PartRef, from the manifest). An action's declared parameters are
	// scalars only, so the lists travel as server-only parameters.
	ParamParts = "_parts"
	// ParamCACertHashes is the list of the CA's certificate hashes the backup recorded ([]string).
	ParamCACertHashes = "_caCertHashes"
)

// Limits and defaults.
const (
	MinKeep            = 1
	MaxKeep            = 90
	DefaultKeep        = 14
	MaxLocalCopies     = 3
	DefaultLocalCopies = 1
	LinkTTL            = 5 * time.Minute
	ApprovalTTL        = time.Hour
	RequestTTL         = 24 * time.Hour
	// MaxCRLGap is how far the CRL number may have moved since the backup for a restore to be allowed.
	MaxCRLGap = 500
	// MaxReason is the longest reason a person gives.
	MaxReason = 200
	// OverdueFactor: a backup is overdue when this many scheduled runs passed without one.
	OverdueFactor = 2
	maxParts      = 8
	partInput     = "part-"
	manifestName  = "manifest.json"
	credentialTag = "CA backup password: " //nolint:gosec // a label, not a credential
)

// States.
const (
	StatusRunning  = "running"
	StatusReceived = "received"
	StatusReady    = "ready"
	StatusFailed   = "failed"

	TriggerScheduled = "scheduled"
	TriggerManual    = "manual"

	PurposeDownload = "download"
	PurposePassword = "password"

	RestoreRunning    = "running"
	RestoreSucceeded  = "succeeded"
	RestoreRolledBack = "rolled_back"
	RestoreFailed     = "failed"
)

// Alert kinds (the server raises them; one open alert per computer, kind and subject).
const (
	AlertFailed       = "ca_backup_failed"
	AlertOverdue      = "ca_backup_overdue"
	AlertKeyDownload  = "ca_backup_key_download"
	AlertPasswordShow = "ca_backup_password_shown"
)

// Audit actions. None carries a password, a file name or a certificate.
const (
	AuditPolicySet      = "ca_backup.policy_set"
	AuditStarted        = "ca_backup.started"
	AuditStored         = "ca_backup.stored"
	AuditFailed         = "ca_backup.failed"
	AuditVerified       = "ca_backup.verified"
	AuditLink           = "ca_backup.download_link"
	AuditDownloaded     = "ca_backup.downloaded"
	AuditPasswordShown  = "ca_backup.password_shown"
	AuditDeleted        = "ca_backup.deleted"
	AuditPruned         = "ca_backup.pruned"
	AuditApprovalAsk    = "ca_backup.approval_requested"
	AuditApprovalDecide = "ca_backup.approval_decided"
	AuditRestoreStarted = "ca_restore.started"
	AuditRestoreEnded   = "ca_restore.ended"
)

// Policy is a computer's backup policy.
type Policy struct {
	DeviceID    uuid.UUID       `json:"deviceId"`
	CAName      string          `json:"caName"`
	Enabled     bool            `json:"enabled"`
	Schedule    json.RawMessage `json:"schedule"`
	IncludeKey  bool            `json:"includeKey"`
	KeepCount   int             `json:"keepCount"`
	LocalCopies int             `json:"localCopies"`
	NextRunAt   *time.Time      `json:"nextRunAt"`
	LastRunAt   *time.Time      `json:"lastRunAt"`
	UpdatedBy   string          `json:"updatedBy"`
	UpdatedAt   time.Time       `json:"updatedAt"`
}

// PolicyInput is what a person sets. IncludeKey has no default: a request without it is refused. Confirm is the CA's name
// typed again; a policy that includes the key also needs a step-up.
type PolicyInput struct {
	CAName      string          `json:"caName"`
	Enabled     bool            `json:"enabled"`
	Schedule    json.RawMessage `json:"schedule"`
	IncludeKey  *bool           `json:"includeKey"`
	KeepCount   int             `json:"keepCount"`
	LocalCopies *int            `json:"localCopies"`
	Confirm     string          `json:"confirm"`
}

// PolicyView is a policy with what the page shows beside it. Policy is null while none is set.
type PolicyView struct {
	Policy *Policy `json:"policy"`
	// ServerBytes is what this computer's backups take on the server's disk.
	ServerBytes int64      `json:"serverBytes"`
	LastBackup  *time.Time `json:"lastBackup"`
	Overdue     bool       `json:"overdue"`
}

// Part is one file of a backup.
type Part struct {
	Name   string `json:"name"`
	Kind   string `json:"kind"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

// Backup is a backup as the console lists it. It never holds the password.
type Backup struct {
	ID                  uuid.UUID  `json:"id"`
	OrganizationID      uuid.UUID  `json:"organizationId"`
	SiteID              uuid.UUID  `json:"siteId"`
	DeviceID            *uuid.UUID `json:"deviceId"`
	DeviceName          string     `json:"deviceName"`
	CAName              string     `json:"caName"`
	CAThumbprint        string     `json:"caThumbprint"`
	CAType              string     `json:"caType"`
	HostName            string     `json:"hostName"`
	OSBuild             string     `json:"osBuild"`
	IncludeKey          bool       `json:"includeKey"`
	KeyProvider         string     `json:"keyProvider"`
	CRLNumber           *int64     `json:"crlNumber"`
	BackupTime          *time.Time `json:"backupTime"`
	Status              string     `json:"status"`
	Reason              string     `json:"reason"`
	Trigger             string     `json:"trigger"`
	Parts               []Part     `json:"parts"`
	Size                int64      `json:"size"`
	StructureVerifiedAt *time.Time `json:"structureVerifiedAt"`
	KeyVerifiedAt       *time.Time `json:"keyVerifiedAt"`
	VerifyNote          string     `json:"verifyNote"`
	StartedBy           string     `json:"startedBy"`
	CreatedAt           time.Time  `json:"createdAt"`
	CompletedAt         *time.Time `json:"completedAt"`
	// DeviceRemoved says the computer is gone: the backup is still here, and only a rebuilt-server restore can use it.
	DeviceRemoved bool `json:"deviceRemoved"`
	// HasPassword says a password is kept in the keystore for it.
	HasPassword bool `json:"hasPassword"`
}

// BackupResult is what the backup action reports (the contract with C1). The parts' bytes arrive as the run's files, named
// as the parts are; Password is present only when the key is included.
type BackupResult struct {
	CAName       string          `json:"caName"`
	CAType       string          `json:"caType"`
	CAThumbprint string          `json:"caThumbprint"`
	CACertHashes []string        `json:"caCertHashes"`
	KeyProvider  string          `json:"keyProvider"`
	IncludeKey   bool            `json:"includeKey"`
	HostName     string          `json:"hostName"`
	OSBuild      string          `json:"osBuild"`
	CRLNumber    *int64          `json:"crlNumber"`
	BackupTime   time.Time       `json:"backupTime"`
	Parts        []Part          `json:"parts"`
	Password     *SealedPassword `json:"password,omitempty"`
	Manifest     json.RawMessage `json:"manifest"`
}

// SealedPassword is the backup's password, sealed on the computer to the organization's credential key (base64 on the
// wire). CredentialID is the credential's ID the seal is bound to.
type SealedPassword struct {
	CredentialID uuid.UUID `json:"credentialId"`
	KeyID        uuid.UUID `json:"keyId"`
	Enc          []byte    `json:"enc"`
	CT           []byte    `json:"ct"`
}

// CredentialKey is the injected _credentialKey: what the computer seals to. Org is part of what the seal is bound to.
type CredentialKey struct {
	ID        uuid.UUID `json:"id"`
	Org       uuid.UUID `json:"org"`
	PublicKey []byte    `json:"publicKey"`
}

// PartRef is a part as an action is told of it (the _parts parameter).
type PartRef struct {
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

// VerifyResult is what a verify action reports. Checks name what was checked, never a file's content.
type VerifyResult struct {
	OK         bool          `json:"ok"`
	Thumbprint string        `json:"thumbprint"`
	Checks     []VerifyCheck `json:"checks"`
}

// VerifyCheck is one check of a verify.
type VerifyCheck struct {
	Name string `json:"name"`
	OK   bool   `json:"ok"`
	Note string `json:"note"`
}

// KnownRevocation is a revocation EasyRMM made itself (an audit row), injected into a restore so that it is re-applied
// even when the live database cannot be read.
type KnownRevocation struct {
	Serial string    `json:"serial"`
	Reason string    `json:"reason"`
	At     time.Time `json:"at"`
}

// RestoreOptions are what a person chooses for a restore in place.
type RestoreOptions struct {
	RestoreConfig    bool `json:"restoreConfig"`
	RestoreTemplates bool `json:"restoreTemplates"`
	// AckOutside is the typed acknowledgement that revocations made outside EasyRMM since the backup cannot be
	// re-applied. Needed only when the live database does not open; the computer says so and the restore is refused
	// without it (needs_ack).
	AckOutside bool `json:"ackOutside"`
}

// RestoreInput is a restore in place. ConfirmComputer and ConfirmCA are typed names; the step-up is the session's.
type RestoreInput struct {
	ConfirmComputer string         `json:"confirmComputer"`
	ConfirmCA       string         `json:"confirmCa"`
	Options         RestoreOptions `json:"options"`
}

// RestorePreview is what the server knows before a restore, for the dialog.
type RestorePreview struct {
	BackupID uuid.UUID `json:"backupId"`
	// KnownRevocations is how many revocations EasyRMM itself made since the backup (they are sent with the restore).
	KnownRevocations int `json:"knownRevocations"`
	// Refusals are the codes of the reasons the server already knows the restore would be refused.
	Refusals []string `json:"refusals"`
	// Open says another restore of this computer is still running.
	Open bool `json:"open"`
}

// Restore is a restore's record.
type Restore struct {
	ID             uuid.UUID       `json:"id"`
	OrganizationID uuid.UUID       `json:"organizationId"`
	SiteID         uuid.UUID       `json:"siteId"`
	BackupID       *uuid.UUID      `json:"backupId"`
	DeviceID       *uuid.UUID      `json:"deviceId"`
	DeviceName     string          `json:"deviceName"`
	CAName         string          `json:"caName"`
	Kind           string          `json:"kind"`
	Status         string          `json:"status"`
	Options        json.RawMessage `json:"options"`
	Journal        json.RawMessage `json:"journal"`
	Reapplied      json.RawMessage `json:"reapplied"`
	Reason         string          `json:"reason"`
	CreatedBy      string          `json:"createdBy"`
	CreatedAt      time.Time       `json:"createdAt"`
	FinishedAt     *time.Time      `json:"finishedAt"`
}

// RestoreStatus is what restore_status reports: the journal of the restore task on the computer.
type RestoreStatus struct {
	State     string          `json:"state"` // running, succeeded, rolled_back, failed, none
	Steps     []RestoreStep   `json:"steps"`
	Reapplied json.RawMessage `json:"reapplied"`
	Reason    string          `json:"reason"`
}

// RestoreStep is one step of the restore's journal.
type RestoreStep struct {
	Name  string    `json:"name"`
	State string    `json:"state"`
	At    time.Time `json:"at"`
	Note  string    `json:"note"`
}

// Approval is a second person's approval of the use of a key-bearing backup.
type Approval struct {
	ID        uuid.UUID  `json:"id"`
	BackupID  uuid.UUID  `json:"backupId"`
	Purpose   string     `json:"purpose"`
	Requester string     `json:"requester"`
	Reason    string     `json:"reason"`
	State     string     `json:"state"`
	Approver  string     `json:"approver,omitempty"`
	CreatedAt time.Time  `json:"createdAt"`
	ExpiresAt time.Time  `json:"expiresAt"`
	DecidedAt *time.Time `json:"decidedAt,omitempty"`
	Mine      bool       `json:"mine"`
	CanDecide bool       `json:"canDecide"`
	Usable    bool       `json:"usable"`
}

// Link is a one-use download link.
type Link struct {
	// Path is the route to GET, with the token in it. The token is shown here once.
	Path      string    `json:"path"`
	ExpiresAt time.Time `json:"expiresAt"`
	// HasPassword says the keystore can show the password next to the download.
	HasPassword bool `json:"hasPassword"`
}
