package fileshares

import (
	"regexp"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit"
)

// NTFS permissions (slice F4) and FSRM quotas (slice F5) of ADR-0076. Both work
// only on a folder inside a share's path; the server refuses the system folders
// by name before any job exists, and the script refuses them again and checks the
// folder is inside a share that is not protected.

// NtfsEntry is one access entry of a folder. SID is null when the account could
// not be translated.
type NtfsEntry struct {
	Account     string  `json:"account"`
	SID         *string `json:"sid"`
	Right       string  `json:"right"`
	Type        string  `json:"type"`
	Inherited   bool    `json:"inherited"`
	Inheritance string  `json:"inheritance"`
	Propagation string  `json:"propagation"`
}

// NtfsAcl is ntfs_acl_get's result: a folder's own and inherited entries.
type NtfsAcl struct {
	Path               string      `json:"path"`
	Share              string      `json:"share"`
	Owner              string      `json:"owner"`
	InheritanceBlocked bool        `json:"inheritanceBlocked"`
	Entries            []NtfsEntry `json:"entries"`
}

// NtfsPreview is ntfs_preview's result: the items under a folder, counted up to
// the bound of 100,000 items or 30 seconds ("at least" when it stopped there).
type NtfsPreview struct {
	Path    string `json:"path"`
	Items   int64  `json:"items"`
	AtLeast bool   `json:"atLeast"`
}

// NtfsDone is what an entry edit answers: the folder's access list and owner as
// they were, in SDDL, for a manual restore (ADR-0076).
type NtfsDone struct {
	Done         bool   `json:"done"`
	PreviousSddl string `json:"previousSddl"`
}

// Quota is one FSRM quota.
type Quota struct {
	Path        string `json:"path"`
	SizeBytes   int64  `json:"sizeBytes"`
	UsageBytes  int64  `json:"usageBytes"`
	PercentUsed int    `json:"percentUsed"`
	Soft        bool   `json:"soft"`
	Disabled    bool   `json:"disabled"`
	Template    string `json:"template"`
}

// QuotaTemplate is one FSRM quota template.
type QuotaTemplate struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	SizeBytes   int64  `json:"sizeBytes"`
	Soft        bool   `json:"soft"`
}

// QuotaTemplates is quota_template_list's result.
type QuotaTemplates struct {
	Templates []QuotaTemplate `json:"templates"`
}

// Quotas is quota_list's result.
type Quotas struct {
	Quotas []Quota `json:"quotas"`
}

// NTFS bound: the largest tree changed without the person confirming a large one.
const (
	NtfsBoundItems   = 100000
	NtfsBoundSeconds = 30
	// ntfsTimeout is 2 hours: a tree of millions of files takes that long.
	ntfsTimeout = 2 * 60 * 60
)

var ntfsRights = map[string]string{ // NTFS right to the share right WeakensAccess knows
	"Read": "Read", "ReadAndExecute": "Read", "Write": "Change", "Modify": "Change", "FullControl": "Full",
}

// UnsafeNtfsPath says whether a folder is one the console never reads or edits:
// a drive root, the Windows folder, Program Files, ProgramData, the Users folder
// itself, System Volume Information, SYSVOL and an EasyRMM or EasyPatch folder.
// (The script also refuses a folder outside every share, which only it can tell.)
func UnsafeNtfsPath(p string) bool {
	p = strings.TrimRight(strings.TrimSpace(p), `\`)
	if len(p) <= 2 {
		return true
	}
	low := strings.ToLower(p)
	rest := low[2:]
	for _, fixed := range []string{`\windows`, `\program files`, `\program files (x86)`, `\programdata`} {
		if rest == fixed || strings.HasPrefix(rest, fixed+`\`) {
			return true
		}
	}
	if rest == `\users` {
		return true
	}
	for _, seg := range strings.Split(low, `\`) {
		if seg == "system volume information" || seg == "sysvol" || strings.HasPrefix(seg, "easyrmm") || strings.HasPrefix(seg, "easypatch") {
			return true
		}
	}
	return false
}

func ntfsPathGuard(p map[string]any) error {
	if UnsafeNtfsPath(rolekit.Str(p, "path")) {
		return rolekit.Refuse("protected_path", "This is a system folder or a drive root; the console does not read or change its permissions.")
	}
	return nil
}

func aceSetGuard(p map[string]any) error {
	if err := ntfsPathGuard(p); err != nil {
		return err
	}
	acct, right := rolekit.Str(p, "account"), rolekit.Str(p, "right")
	if rolekit.Str(p, "type") == "Deny" && LockOut(acct) {
		return rolekit.Refuse("would_lock_out", "Denying this account could lock everyone, or the administrators, out of the folder.")
	}
	if rolekit.Str(p, "type") == "Allow" && WeakensAccess(acct, ntfsRights[right]) {
		return rolekit.Refuse("weakens_access", "This would let everyone change the folder. Reading may be granted; changing or full control may not.")
	}
	return nil
}

// aceRemoveGuard refuses to remove the entries the folder cannot do without.
func aceRemoveGuard(p map[string]any) error {
	if err := ntfsPathGuard(p); err != nil {
		return err
	}
	switch name, domain := account(rolekit.Str(p, "account")); {
	case strings.ToUpper(strings.TrimSpace(rolekit.Str(p, "account"))) == "S-1-5-18",
		strings.ToUpper(strings.TrimSpace(rolekit.Str(p, "account"))) == "S-1-5-32-544",
		name == "system" && (domain == "" || domain == "nt authority"),
		name == "administrators" && (domain == "" || domain == "builtin"):
		return rolekit.Refuse("would_lock_out", "SYSTEM and the Administrators keep Full Control of every folder.")
	}
	return nil
}

var templatePattern = regexp.MustCompile(`^[\p{L}\p{N}][\p{L}\p{N} ._\-()%,]*$`)

// quotaSetGuard: the folder is checked as for every NTFS action, and the limit
// is a template or a size in megabytes, never both and never neither.
func quotaSetGuard(p map[string]any) error {
	if err := ntfsPathGuard(p); err != nil {
		return err
	}
	_, hasSize := p["sizeMB"]
	hasTemplate := rolekit.Str(p, "template") != ""
	if hasSize == hasTemplate {
		return rolekit.Invalid("template", "Give a template or a size in megabytes, not both.")
	}
	return nil
}

func pathParam() winmod.Param {
	return winmod.Param{Name: "path", Type: winmod.Path, Required: true, Max: 260}
}

// ntfsActions and quotaActions are the F4 and F5 actions.
func ntfsActions() []winmod.Action {
	get := sensitive(entry(tier0, "ntfs_acl_get", "Read a folder's permissions", 60, winmod.Typed[NtfsAcl](), pathParam()))
	get.Check = ntfsPathGuard
	preview := entry(tier0, "ntfs_preview", "Count the items under a folder", 60, winmod.Typed[NtfsPreview](), pathParam())
	preview.Check = ntfsPathGuard

	entryParams := []winmod.Param{
		device(), pathParam(), acct(),
		{Name: "right", Type: winmod.Enum, Required: true, Values: []string{"Read", "ReadAndExecute", "Write", "Modify", "FullControl"}},
		{Name: "type", Type: winmod.Enum, Required: true, Values: []string{"Allow", "Deny"}},
		{Name: "appliesTo", Type: winmod.Enum, Required: true, Values: []string{"folder_subfolders_files", "folder_subfolders", "folder_files", "folder_only"}},
		{Name: "largeTree", Type: winmod.Bool},
	}
	set := entry(tier3, "ntfs_ace_set", "Add a permission entry to a folder", ntfsTimeout, winmod.Typed[NtfsDone](), entryParams...)
	set.Check = aceSetGuard
	set.OneAtATime, set.AuditFromResult = "ntfs", []string{"previousSddl"}
	remove := entry(tier3, "ntfs_ace_remove", "Remove an account's own entries from a folder", ntfsTimeout, winmod.Typed[NtfsDone](),
		device(), pathParam(), acct(), winmod.Param{Name: "largeTree", Type: winmod.Bool})
	remove.Check = aceRemoveGuard
	remove.OneAtATime, remove.AuditFromResult = "ntfs", []string{"previousSddl"}
	return []winmod.Action{get, preview, set, remove}
}

func quotaActions() []winmod.Action {
	list := entry(tier0, "quota_list", "List the FSRM quotas", 60, winmod.Typed[Quotas]())
	list.CountField = "quotas"
	// The quota-nearly-full alert reads the usage from this snapshot hourly.
	list.Freshness, list.Schedule = 5*time.Minute, time.Hour
	set := entry(tier2, "quota_set", "Set a folder's quota", 60, winmod.Typed[Done](), device(), pathParam(),
		winmod.Param{Name: "sizeMB", Type: winmod.Int, Min: 1, Max: 1 << 30},
		winmod.Param{Name: "template", Type: winmod.Text, Max: 100, Pattern: templatePattern},
		winmod.Param{Name: "soft", Type: winmod.Bool},
		winmod.Param{Name: "belowUsage", Type: winmod.Bool})
	set.Check = quotaSetGuard
	templates := entry(tier0, "quota_template_list", "List the FSRM quota templates", 60, winmod.Typed[QuotaTemplates]())
	templates.CountField = "templates"
	remove := entry(tier2, "quota_remove", "Remove a folder's quota", 30, winmod.Typed[Done](), device(), pathParam())
	remove.Check = ntfsPathGuard
	return []winmod.Action{list, templates, set, remove}
}
