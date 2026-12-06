package fileshares

import (
	"regexp"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit"
)

// FolderBrowse is folder_browse's result, in the shape of the console's one folder browser: the fixed disks, and, for
// a path, its sub-folders (never files). Defaults is always empty here; the browser shares its shape with Hyper-V's.
type FolderBrowse struct {
	Path      string          `json:"path"`
	Parent    string          `json:"parent"`
	Volumes   []BrowseVolume  `json:"volumes"`
	Defaults  []BrowseDefault `json:"defaults"`
	Items     []BrowseFolder  `json:"items"`
	Truncated bool            `json:"truncated"`
}

// BrowseVolume is a fixed disk with its free space.
type BrowseVolume struct {
	Path      string `json:"path"`
	Label     string `json:"label"`
	FreeBytes int64  `json:"freeBytes"`
	SizeBytes int64  `json:"sizeBytes"`
}

// BrowseDefault is a shortcut folder; the share browser has none.
type BrowseDefault struct {
	Label string `json:"label"`
	Path  string `json:"path"`
}

// BrowseFolder is one sub-folder.
type BrowseFolder struct {
	Name string `json:"name"`
	Path string `json:"path"`
	Kind string `json:"kind"`
}

var shortName = regexp.MustCompile(`~[0-9]`)

// UnsafeBrowsePath says whether the folder picker never lists a folder: one that belongs to Windows or a program (the
// first folder of a disk named Windows, Program Files, Program Files (x86), System Volume Information or the recycle
// bin), SYSVOL or an EasyRMM or EasyPatch folder at any depth, or a path with a short (8.3) name. A drive root is fine:
// browsing into a disk is allowed (picking it is not, see unsafePath). The script checks again on the real folders.
func UnsafeBrowsePath(p string) bool {
	p = strings.TrimSpace(p)
	if len(p) < 3 {
		return true
	}
	segs := strings.FieldsFunc(strings.ToLower(p[3:]), func(r rune) bool { return r == '\\' })
	for i, s := range segs {
		switch {
		case shortName.MatchString(s), s == "sysvol", strings.HasPrefix(s, "easyrmm"), strings.HasPrefix(s, "easypatch"):
			return true
		case i == 0 && (s == "windows" || s == "program files" || s == "program files (x86)" || s == "system volume information" || s == "$recycle.bin"):
			return true
		}
	}
	return false
}

func browseGuard(p map[string]any) error {
	if path := rolekit.Str(p, "path"); path != "" && UnsafeBrowsePath(path) {
		return rolekit.Refuse("protected_path", "This folder belongs to Windows or to a program, or is an EasyRMM folder. It is not listed.")
	}
	return nil
}

// folderBrowseAction is the read behind the share form's folder picker. It names the computer's folders, so it needs
// shares.manage (the permission to make a share), not shares.view, and its answer is kept for minutes only.
func folderBrowseAction() winmod.Action {
	a := entry(tier0, "folder_browse", "Browse the folders of this computer", 60, winmod.Typed[FolderBrowse](),
		winmod.Param{Name: "path", Type: winmod.Path, Max: 260})
	a.Permission, a.Keep, a.Check, a.CountField = rbac.PermSharesManage, 15*time.Minute, browseGuard, "items"
	return a
}
