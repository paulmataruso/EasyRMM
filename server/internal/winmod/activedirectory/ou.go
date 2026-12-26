package activedirectory

import (
	"regexp"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Organizational units (ADR-0128). ou_tree browses them; these read one and
// change them.

// OUChildren counts what is directly inside an organizational unit.
type OUChildren struct {
	Users     int `json:"users"`
	Computers int `json:"computers"`
	Groups    int `json:"groups"`
	Units     int `json:"units"`
	Other     int `json:"other"`
}

// LinkedGPO is a Group Policy object linked to an organizational unit. Name
// is empty when the object could not be read.
type LinkedGPO struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Enabled  bool   `json:"enabled"`
	Enforced bool   `json:"enforced"`
}

// OUDetail is ou_get's result.
type OUDetail struct {
	DN                  string `json:"dn"`
	Name                string `json:"name"`
	Parent              string `json:"parent"`
	Description         string `json:"description"`
	ProtectedFromDelete bool   `json:"protectedFromDelete"`
	// Writable is false for what is never changed here; Reason says why.
	Writable bool       `json:"writable"`
	Reason   string     `json:"reason"`
	Children OUChildren `json:"children"`
	// Inside is every object at any depth, counted up to 10,000.
	Inside            int         `json:"inside"`
	BlocksInheritance bool        `json:"blocksInheritance"`
	GPOs              []LinkedGPO `json:"gpos"`
}

// OUPlaced is where an organizational unit is after it was created, renamed
// or moved.
type OUPlaced struct {
	DN string `json:"dn"`
}

// ouNamePattern is a new organizational unit's name: what a distinguished
// name the server accepts can hold, so that it can be browsed afterwards.
var ouNamePattern = regexp.MustCompile(`^[\p{L}\p{N}]([\p{L}\p{N} ._-]*[\p{L}\p{N}._-])?$`)

func ouActions() []winmod.Action {
	dn := winmod.Param{Name: "dn", Type: winmod.DN, Required: true}
	name := winmod.Param{Name: "name", Type: winmod.Name, Required: true, Max: 64, Pattern: ouNamePattern}
	description := winmod.Param{Name: "description", Type: winmod.Text, Max: 200, AllowEmpty: true}
	protect := winmod.Param{Name: "protect", Type: winmod.Bool}
	removeProtection := winmod.Param{Name: "removeProtection", Type: winmod.Bool}

	get := read("ou_get", "Read an organizational unit", 90, rbac.PermADView, dn)
	get.Decode = winmod.Typed[OUDetail]()

	create := write("ou_create", "Create an organizational unit", 60, rbac.PermADManage, withCredential(
		winmod.Param{Name: "parent", Type: winmod.DN, Required: true}, name, description, protect))
	create.Decode, create.Confirm, create.Subject = winmod.Typed[OUPlaced](), true, "name"

	rename := write("ou_rename", "Rename an organizational unit", 60, rbac.PermADManage, withCredential(dn, name))
	rename.Decode, rename.Confirm, rename.Subject = winmod.Typed[OUPlaced](), true, "dn"

	set := write("ou_set", "Change an organizational unit", 60, rbac.PermADManage, withCredential(dn, description, protect))
	set.Decode, set.Confirm, set.Subject = winmod.Typed[Changed](), true, "dn"

	// Moving changes what applies to everything inside, so it asks for a
	// step-up as deleting does.
	move := write("ou_move", "Move an organizational unit", 90, rbac.PermADManage, withCredential(dn,
		winmod.Param{Name: "targetOu", Type: winmod.DN, Required: true}, removeProtection))
	move.Decode, move.Destructive, move.Subject = winmod.Typed[OUPlaced](), true, "dn"

	del := write("ou_delete", "Delete an organizational unit", 90, rbac.PermADManage, withCredential(dn, removeProtection))
	del.Decode, del.Destructive, del.Subject = winmod.Typed[Done](), true, "dn"

	return []winmod.Action{get, create, rename, set, move, del}
}
