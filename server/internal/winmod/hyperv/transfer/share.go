package transfer

import (
	"regexp"
	"strings"
	"unicode"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

// Export to a share and import with copy (ADR-0115 section 5, W3-5). The share is reached as the Hyper-V host's own computer
// account: no credential is stored or sent. The server (internal/hyperv) checks that the computer that serves the share is one of
// the organization's and that the caller may manage Hyper-V on it, and says whether the connection has to be encrypted.

// The names of the three requests that reach a share, which the server's gate tells apart.
const (
	ActionExportShare = "hyperv.vm_export_share"
	ActionShareCheck  = "hyperv.import_share_check"
	ActionImport      = "hyperv.vm_import"
	ModeCopy          = "copy"
)

// shareParts is \\server\share\folder...: the server, the share and at least one folder.
var (
	shareParts     = regexp.MustCompile(`^\\\\([A-Za-z0-9][A-Za-z0-9._-]*)\\([^\\]+)((?:\\[^\\]+)+)\\?$`)
	adminShare     = regexp.MustCompile(`(?i)^([a-z]|admin|ipc|print|fax)\$$`)
	shareShortName = regexp.MustCompile(`~[0-9]`)
)

const shareForbidden = "[]`*?\"<>|:/"

// ShareServer is the server a share path names; ok is false when the path is not a folder on a share that may be used.
func ShareServer(path string) (string, bool) {
	if CheckSharePath(path) != "" {
		return "", false
	}
	return shareParts.FindStringSubmatch(path)[1], true
}

// CheckSharePath is the console's and the server's rule for a folder on a share; the script checks it again. It answers "" or a
// sentence.
func CheckSharePath(s string) string {
	m := shareParts.FindStringSubmatch(s)
	if m == nil || len(s) > 260 {
		return `Use a folder on a share, as \\server\share\folder.`
	}
	if adminShare.MatchString(m[2]) {
		return "An administrative share is not used."
	}
	parts := append([]string{m[2]}, strings.Split(strings.Trim(m[3], `\`), `\`)...)
	for i, seg := range parts {
		switch {
		case seg == "." || seg == ".." || strings.HasSuffix(seg, ".") || strings.HasSuffix(seg, " "):
			return "The path has a part that is not a plain name."
		case strings.ContainsAny(seg, shareForbidden) || strings.IndexFunc(seg, unicode.IsControl) >= 0:
			return "The path has a character that is not allowed."
		case shareShortName.MatchString(seg):
			return "The path must not use a short (8.3) name."
		case i > 0 && strings.HasPrefix(strings.ToLower(seg), ".easyrmm-partial-"):
			return "This folder holds a file that is still being written, and is not used."
		}
	}
	return ""
}

// checkImportPath accepts a folder or file of the host, or a folder on a share; which of the two the request needs is its mode's.
func checkImportPath(s string) string {
	if strings.HasPrefix(s, `\\`) {
		return CheckSharePath(s)
	}
	return hvlib.CheckPath(s)
}

func sharePath() winmod.Param {
	return winmod.Param{Name: "path", Type: winmod.Text, Required: true, Min: 3, Max: 260, Check: CheckSharePath}
}

// createFolder asks for the missing levels of the folder to be made; without it a folder that is not there is refused.
func createFolder() winmod.Param { return winmod.Param{Name: "createFolder", Type: winmod.Bool} }

func shareDevice(required bool) winmod.Param {
	return winmod.Param{Name: "shareDeviceId", Type: winmod.GUID, Required: required}
}

// checkImport holds vm_import's parameters to its mode: a copy names a share, the computer that serves it and a folder to copy
// into; every other import is in place, from a folder of the host.
func checkImport(p map[string]any) error {
	path, _ := p["path"].(string)
	mode, _ := p["mode"].(string)
	onShare := strings.HasPrefix(path, `\\`)
	_, hasDest := p["destination"]
	_, hasShare := p["shareDeviceId"]
	_, hasID := p["idMode"]
	_, hasMake := p["createFolder"]
	if mode != ModeCopy {
		if onShare {
			return apperr.Invalid("params.path", "A folder on a share is imported with a copy.")
		}
		if hasDest || hasShare || hasID || hasMake {
			return apperr.Invalid("params.mode", "Those fields belong to an import with a copy.")
		}
		return nil
	}
	switch {
	case !onShare:
		return apperr.Invalid("params.path", `An import with a copy starts from a folder on a share, as \\server\share\folder.`)
	case !hasDest:
		return apperr.Invalid("params.destination", "Choose the folder of this computer to copy into.")
	case !hasShare:
		return apperr.Invalid("params.shareDeviceId", "Choose the computer that serves the share.")
	}
	return nil
}

// shareActions are the two actions of their own: the export to a share (tier 3) and the check of an export on a share (a read).
func shareActions(vm []winmod.Param) []winmod.Action {
	manage := rbac.PermHyperVManage

	export := hvlib.Tier3(src, "vm_export_share", "Export a virtual machine to a share", 120, manage, "vmName",
		append(append([]winmod.Param{}, vm...), sharePath(), shareDevice(true), sizeMb(), createFolder(), hvlib.OpID(true))...)
	export.Operation, export.Invalidates, export.Wait = "write", drops, hvlib.WaitTier3
	export.Decode, export.AuditFromResult, export.Guard = winmod.Typed[Started](), []string{"opId", "state"}, hvlib.GuardNotClustered

	check := hvlib.Read(src, "import_share_check", "Check an export on a share", 300, manage, sharePath(), shareDevice(true))
	check.Gated = true
	check.Decode, check.Wait, check.AuditFromResult = winmod.Typed[ShareChecked](), hvlib.WaitChange, []string{"name", "id", "encryption"}

	return []winmod.Action{export, check}
}
