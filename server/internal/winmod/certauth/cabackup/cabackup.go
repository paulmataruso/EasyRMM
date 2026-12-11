// Package cabackup is the Windows side of backing up and restoring a certificate authority (ADR-0103, package C1): the scripts
// that run on the CA's computer. The server side (policy, schedule, storing the parts, the password's credential, the download, the
// alerts) is package cabackups; the Go types below are the contract between the two, and a test holds them to each other.
//
// Five actions of the certificate authority module:
//
//   - backup: Backup-CARoleService into a folder of the script's own, then the parts as the run's files: the database (a zip), the CA key
//     (a .p12 whose password the script made; only when the key is included), the configuration (reg.exe export), the published
//     templates and CertEnroll. The password is sealed at once to the organization's credential key (HPKE), so it leaves the
//     computer only as sealed text. The newest backups also stay on the CA, in a folder only SYSTEM and Administrators use.
//   - backup_verify and backup_verify_key: the parts come back as the run's inputs. The first checks their structure; the second also
//     opens the .p12 with the password (sent as a secret) and checks that the key signs and belongs to the CA certificate.
//   - restore: checks everything that can be checked before a change, moves the parts into a protected folder, and hands the work to a
//     SYSTEM scheduled task (hostrun root CA) that survives the agent, the server and a restart. See src/steps.txt for the steps and
//     what a restart does at each.
//   - restore_status: the task's journal.
//
// What is never here (ADR-0076 section "Never exposed", amended by ADR-0103 for these scripts only): a CA key operation of the script's
// own. The key moves only inside Backup-CARoleService's .p12. TestAllowlist holds the scripts to the cmdlets and verbs they may use.
package cabackup

import (
	"embed"
	"encoding/json"
	"regexp"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

// The actions' names (package cabackups has the same constants: the contract).
const (
	ActionBackup       = "certificate_authority.backup"
	ActionVerify       = "certificate_authority.backup_verify"
	ActionVerifyKey    = "certificate_authority.backup_verify_key"
	ActionRestore      = "certificate_authority.restore"
	ActionRestoreState = "certificate_authority.restore_status"
)

// The names of the parts a backup holds. A part is also the name of an input of the actions that take them (InputPrefix + name).
const (
	PartDatabase   = "database.zip"
	PartKey        = "ca-key.p12"
	PartConfig     = "config.reg"
	PartTemplates  = "templates.json"
	PartCertEnroll = "certenroll.zip"
	InputPrefix    = "part-"
)

// MaxPart is the most one part may hold: the most one run file may hold (WP-M2).
const MaxPart = 64 << 20

// Parts are the names of the parts, in the order the script makes them.
var Parts = []string{PartDatabase, PartKey, PartConfig, PartTemplates, PartCertEnroll}

// Inputs are the names of the inputs of the actions that take the parts.
func Inputs() []string {
	out := make([]string, 0, len(Parts))
	for _, p := range Parts {
		out = append(out, InputPrefix+p)
	}
	return out
}

// Part is one file of a backup, as the result lists it.
type Part struct {
	Name   string `json:"name"`
	Kind   string `json:"kind"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

// SealedPassword is the backup's password, sealed on the computer to the organization's credential key.
type SealedPassword struct {
	CredentialID uuid.UUID `json:"credentialId"`
	KeyID        uuid.UUID `json:"keyId"`
	Enc          []byte    `json:"enc"`
	CT           []byte    `json:"ct"`
}

// BackupResult is the backup action's result. Password is present only when the key is included.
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

// VerifyCheck is one check of a verify. A check names what it looked at and never a file's content.
type VerifyCheck struct {
	Name string `json:"name"`
	OK   bool   `json:"ok"`
	Note string `json:"note"`
}

// VerifyResult is a verify action's result; Thumbprint is the key's certificate (key verify only).
type VerifyResult struct {
	OK         bool          `json:"ok"`
	Thumbprint string        `json:"thumbprint"`
	Checks     []VerifyCheck `json:"checks"`
}

// RestoreStarted is the restore action's result: the task has the work.
type RestoreStarted struct {
	Started bool   `json:"started"`
	OpID    string `json:"opId"`
}

// RestoreStep is one step of the restore's journal.
type RestoreStep struct {
	Name  string     `json:"name"`
	State string     `json:"state"`
	At    *time.Time `json:"at"`
	Note  string     `json:"note"`
}

// RestoreStatus is restore_status's result: running, succeeded, rolled_back, failed, or none (no such restore on this computer).
type RestoreStatus struct {
	State     string          `json:"state"`
	Steps     []RestoreStep   `json:"steps"`
	Reapplied json.RawMessage `json:"reapplied"`
	Reason    string          `json:"reason"`
}

var (
	caNamePattern     = regexp.MustCompile(`^[\p{L}\p{N}][\p{L}\p{N} ._()@$'-]{0,127}$`)
	thumbprintPattern = regexp.MustCompile(`^[0-9A-Fa-f]{40,64}$`)
	opIDPattern       = regexp.MustCompile(`^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$`)
	timePattern       = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$`)
	buildPattern      = regexp.MustCompile(`^\d{1,5}(\.\d{1,6}){1,3}$`)
)

func caName() winmod.Param {
	return winmod.Param{Name: "caName", Type: winmod.Text, Required: true, Max: 128, Pattern: caNamePattern}
}

func opID() winmod.Param {
	return winmod.Param{Name: "opId", Type: winmod.Text, Required: true, Min: 36, Max: 36, Pattern: opIDPattern}
}

func script(name string) string {
	b, err := scriptFS.ReadFile("scripts/" + name + ".ps1")
	if err != nil {
		panic(err)
	}
	return string(b)
}

// Script is the text of an action's script as the agent receives it.
func Script(name string) string { return script(name) }

func base(name, label string, timeout int, decode func(json.RawMessage) (json.RawMessage, error), params ...winmod.Param) winmod.Action {
	return winmod.Action{
		Module: modules.CertificateAuthority, Name: "certificate_authority." + name, Label: label, Version: 1,
		Script: script(name), ScriptSHA256: pins[name], Params: params, Timeout: timeout, Decode: decode,
		Permission: rbac.PermCAManage, Keep: 7 * 24 * time.Hour,
		// A backup, a check and a restore never overlap on one computer.
		OneAtATime: "ca_backup",
	}
}

// Actions are the five CA backup and restore actions (ADR-0103 section 5.5).
func Actions() []winmod.Action {
	// backup: tier 1. The result holds the sealed password, so it is kept briefly and opened only with ca.manage.
	backup := base("backup", "Back up the certification authority", 1800, winmod.Typed[BackupResult](),
		caName(),
		winmod.Param{Name: "includeKey", Type: winmod.Bool, Required: true},
		winmod.Param{Name: "localCopies", Type: winmod.Int, Min: 0, Max: 3})
	backup.Sensitive, backup.SensitivePermission, backup.Keep = true, rbac.PermCAManage, 15*time.Minute

	verifyParams := []winmod.Param{caName(),
		{Name: "includeKey", Type: winmod.Bool, Required: true},
		{Name: "thumbprint", Type: winmod.Text, Required: true, Max: 64, Pattern: thumbprintPattern},
		{Name: "kind", Type: winmod.Enum, Required: true, Values: []string{"structure", "key"}}}
	verify := base("backup_verify", "Check the structure of a CA backup", 600, winmod.Typed[VerifyResult](), verifyParams...)
	verify.Inputs = Inputs()
	verifyKey := base("backup_verify_key", "Check the key of a CA backup", 600, winmod.Typed[VerifyResult](),
		append(append([]winmod.Param{}, verifyParams...), winmod.Param{Name: "password", Type: winmod.Text, Required: true, Max: 128, Secret: true})...)
	verifyKey.Inputs = Inputs()

	// restore: tier 3, the computer's name typed. The starter ends at once; the work is the SYSTEM task's.
	restore := base("restore", "Restore the certification authority from a backup", 900, winmod.Typed[RestoreStarted](),
		winmod.Param{Name: "device", Type: winmod.Name, Required: true, Max: 64},
		opID(), caName(),
		winmod.Param{Name: "backupTime", Type: winmod.Text, Required: true, Max: 40, Pattern: timePattern},
		winmod.Param{Name: "crlNumber", Type: winmod.Int, Min: 0, Max: 1 << 62},
		winmod.Param{Name: "maxCrlGap", Type: winmod.Int, Min: 1, Max: 10000},
		winmod.Param{Name: "caThumbprint", Type: winmod.Text, Required: true, Max: 64, Pattern: thumbprintPattern},
		winmod.Param{Name: "osBuild", Type: winmod.Text, Max: 40, Pattern: buildPattern},
		winmod.Param{Name: "restoreConfig", Type: winmod.Bool},
		winmod.Param{Name: "restoreTemplates", Type: winmod.Bool},
		winmod.Param{Name: "ackOutside", Type: winmod.Bool})
	restore.Inputs = Inputs()
	restore.Changes, restore.Destructive, restore.Subject, restore.SubjectIsDeviceName = true, true, "device", true

	// restore_status: a read of the task's journal, tier 0. It is not part of the one-at-a-time group (it is asked for while a restore runs).
	status := base("restore_status", "Read a CA restore's progress", 60, winmod.Typed[RestoreStatus](), opID())
	status.Permission, status.Keep, status.OneAtATime = rbac.PermCAView, time.Hour, ""

	return []winmod.Action{backup, verify, verifyKey, restore, status}
}
