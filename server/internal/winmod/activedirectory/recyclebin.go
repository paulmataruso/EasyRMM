package activedirectory

import (
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The AD Recycle Bin (ADR-0127): reading the deleted objects, restoring one
// and turning the Recycle Bin on.

// DeletedObject is a row of recyclebin_list.
type DeletedObject struct {
	// ID is the object's GUID: an organizational unit has no SID.
	ID   string `json:"id"`
	Name string `json:"name"`
	Sam  string `json:"sam"`
	// Type is user, group, computer, ou or other.
	Type string `json:"type"`
	// Parent is the DN it was deleted from; ParentDeleted says that
	// container is deleted too.
	Parent        string     `json:"parent"`
	ParentDeleted bool       `json:"parentDeleted"`
	DeletedAt     *time.Time `json:"deletedAt"`
}

// DeletedPage is recyclebin_list's result: whether the Recycle Bin is on, how
// long a deleted object can be restored, and a page of deleted objects,
// newest first. Items is empty while the Recycle Bin is off.
type DeletedPage struct {
	Enabled      bool            `json:"enabled"`
	Forest       string          `json:"forest"`
	LifetimeDays int             `json:"lifetimeDays"`
	Items        []DeletedObject `json:"items"`
	Next         *string         `json:"next"`
	Scanned      int             `json:"scanned"`
}

// Restored is what recyclebin_restore brought back, and where.
type Restored struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Sam        string `json:"sam"`
	Type       string `json:"type"`
	RestoredTo string `json:"restoredTo"`
}

// deletedCursor is recyclebin_list's cursor: the deletion time and GUID of the
// last row of the page before.
var deletedCursor = regexp.MustCompile(`^[0-9]{14}\|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`)

func recyclebinActions() []winmod.Action {
	list := read("recyclebin_list", "List deleted directory objects", 120, rbac.PermADView, pMatch,
		winmod.Param{Name: "kind", Type: winmod.Enum, Values: []string{"all", "user", "group", "computer", "ou", "other"}},
		winmod.Param{Name: "after", Type: winmod.Text, Pattern: deletedCursor, Max: 51}, pPageSize)
	list.Decode, list.CountField = winmod.Typed[DeletedPage](), "items"

	restore := write("recyclebin_restore", "Restore a deleted directory object", 120, rbac.PermADManage, withCredential(
		winmod.Param{Name: "id", Type: winmod.GUID, Required: true},
		winmod.Param{Name: "targetOu", Type: winmod.DN},
		serviceConfirm(rbac.PermADManage)))
	restore.Decode, restore.Destructive, restore.Subject = winmod.Typed[Restored](), true, "id"
	restore.AuditFromResult = []string{"name", "sam", "type", "restoredTo"}

	// Forest-wide and for good, so the person types the forest's name.
	enable := write("recyclebin_enable", "Turn on the directory's Recycle Bin", 120, rbac.PermADManage, withCredential(
		winmod.Param{Name: "forest", Type: winmod.Name, Required: true, Max: 253}))
	enable.Decode, enable.Destructive, enable.Subject = winmod.Typed[Done](), true, "forest"

	return []winmod.Action{list, restore, enable}
}
