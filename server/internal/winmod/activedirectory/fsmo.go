package activedirectory

import (
	"regexp"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The operations master roles of ADR-0134: who holds them, and transferring
// them. Seizing a role (-Force) is deliberately not an action.

// RoleHolder is one of the five roles: schema and naming are the forest's,
// pdc, rid and infrastructure the domain's.
type RoleHolder struct {
	Role   string `json:"role"`
	Holder string `json:"holder"`
	Site   string `json:"site"`
	// Answers is whether the holder answered a read of its RootDSE.
	Answers bool `json:"answers"`
}

// RoleController is a writable controller of the forest, which could take a role.
type RoleController struct {
	Name          string `json:"name"`
	Domain        string `json:"domain"`
	Site          string `json:"site"`
	GlobalCatalog bool   `json:"globalCatalog"`
}

// Roles is fsmo_read's result.
type Roles struct {
	Domain      string `json:"domain"`
	Forest      string `json:"forest"`
	MultiDomain bool   `json:"multiDomain"`
	// AllGlobalCatalog is whether every controller of this domain is a Global Catalog.
	AllGlobalCatalog bool `json:"allGlobalCatalog"`
	// Complete is false when a domain of the forest did not answer.
	Complete    bool             `json:"complete"`
	Roles       []RoleHolder     `json:"roles"`
	Controllers []RoleController `json:"controllers"`
}

// RolesMoved is fsmo_move's result: what was moved to the target, and who held
// those roles before and after.
type RolesMoved struct {
	Target string   `json:"target"`
	Moved  []string `json:"moved"`
	Before string   `json:"before"`
	After  string   `json:"after"`
}

const oneRole = `(schema|naming|pdc|rid|infrastructure)`

var rolesPattern = regexp.MustCompile(`^` + oneRole + `(,` + oneRole + `){0,4}$`)

// eachRoleOnce refuses a list that names a role twice.
func eachRoleOnce(list string) string {
	seen := map[string]bool{}
	for _, r := range strings.Split(list, ",") {
		if seen[r] {
			return "Each role is named once."
		}
		seen[r] = true
	}
	return ""
}

func fsmoActions() []winmod.Action {
	roles := read("fsmo_read", "Read the domain controller roles", 120, rbac.PermADView)
	roles.Decode, roles.CountField, roles.Freshness = winmod.Typed[Roles](), "roles", 5*time.Minute

	move := write("fsmo_move", "Move domain controller roles", 300, rbac.PermADManage, withCredential(
		winmod.Param{Name: "roles", Type: winmod.Text, Required: true, Max: 64, Pattern: rolesPattern, Check: eachRoleOnce},
		winmod.Param{Name: "target", Type: winmod.Name, Required: true, Max: 255}))
	move.Decode, move.Destructive, move.Subject = winmod.Typed[RolesMoved](), true, "target"
	move.AuditFromResult = []string{"before", "after"}

	return []winmod.Action{roles, move}
}
