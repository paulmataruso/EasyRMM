package grouppolicy

import (
	"encoding/json"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// BackupFile is one file of a GPO as backup_read returns it: its path under the GPO's tree, size and SHA-256, and gzip in base64.
type BackupFile struct {
	Path   string `json:"path"`
	Size   int    `json:"size"`
	SHA256 string `json:"sha256"`
	GZ     string `json:"gz"`
}

// BackupRead is group_policy.backup_read's result.
type BackupRead struct {
	GPOID    string       `json:"gpoId"`
	Area     string       `json:"area"`
	Versions Versions     `json:"versions"`
	Files    []BackupFile `json:"files"`
	TooLarge bool         `json:"tooLarge"`
}

// Edited is the answer of a change made by editing a backup and importing it: the change, whether the files that landed are the ones
// meant, and what the script put back.
type Edited struct {
	Changed
	Verified bool     `json:"verified"`
	Notes    []string `json:"notes"`
}

var (
	pArea     = winmod.Param{Name: "area", Type: winmod.Enum, Required: true, Values: []string{AreaSecurity, AreaAudit, AreaScripts, AreaPreferences, AreaFirewall, AreaRedirection}}
	pTransfer = winmod.Param{Name: "transferId", Type: winmod.GUID, Required: true}
)

func editActions() []winmod.Action {
	read := read("backup_read", "Read the files of a GPO's settings", 300, pID, pArea)
	read.Decode, read.Freshness = winmod.Typed[BackupRead](), time.Minute

	stage := write("edit_stage", "Send an edit to the controller", 60, rbac.PermGPOManage, []winmod.Param{
		pTransfer,
		{Name: "index", Type: winmod.Int, Required: true, Min: 0, Max: EditChunks - 1},
		{Name: "count", Type: winmod.Int, Required: true, Min: 1, Max: EditChunks},
		{Name: "chunk", Type: winmod.Text, Required: true, Min: 4, Max: ChunkChars, Pattern: b64Chunk},
	})
	stage.Changes, stage.Decode, stage.Check = false, winmod.Typed[Staged](), nil

	edit := write("backup_edit", "Change a GPO's settings through a backup and an import", 600, rbac.PermGPOManage,
		change(pID, pArea, pTransfer,
			winmod.Param{Name: "parts", Type: winmod.Int, Required: true, Min: 1, Max: EditChunks},
			winmod.Param{Name: "zipSha256", Type: winmod.Text, Required: true, Pattern: sha256Hex, Max: 64}))
	edit.Decode = decodeEdited
	return []winmod.Action{read, stage, edit}
}

func decodeEdited(data json.RawMessage) (json.RawMessage, error) {
	v, err := strict[Edited](data)
	if err != nil {
		return nil, err
	}
	if v.Backup != nil {
		v.Backup.Zip = ""
	}
	return json.Marshal(v)
}
