package activedirectory

import (
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Group managed service accounts (ADR-0135).

var (
	// gmsaNamePattern is a sAMAccountName short enough for a service account
	// (15 characters, without the $ Windows adds).
	gmsaNamePattern = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9._-]{0,13}[A-Za-z0-9_-])?$`)
	hostNamePattern = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$`)
	// allowedPattern is domain SIDs, comma separated (the length bounds how many).
	allowedPattern = regexp.MustCompile(`^S-1-5-21(-\d{1,10}){4}(,S-1-5-21(-\d{1,10}){4})*$`)
)

// spn is one service principal name: class/host, with an optional port or
// instance and service name. None of its characters means anything in an LDAP
// filter.
const spn = `[A-Za-z0-9._-]+/[A-Za-z0-9._-]+(:[A-Za-z0-9_$-]+)?(/[A-Za-z0-9._-]+)?`

// spnsPattern is names separated by commas; empty clears them.
var spnsPattern = regexp.MustCompile(`^(` + spn + `(,` + spn + `)*)?$`)

// KdsKey is the forest's key from which service account passwords are made:
// none, waiting (not yet usable), ready or unknown (it could not be read).
type KdsKey struct {
	State       string     `json:"state"`
	EffectiveAt *time.Time `json:"effectiveAt"`
	UsableAt    *time.Time `json:"usableAt"`
}

// GmsaPrincipal is a computer or group that may read a service account's
// password. ID is empty when the directory could not resolve it.
type GmsaPrincipal struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Kind string `json:"kind"`
}

// Gmsa is one group managed service account. It never holds the password.
type Gmsa struct {
	ID           string          `json:"id"`
	Name         string          `json:"name"`
	DNSName      string          `json:"dnsName"`
	Enabled      bool            `json:"enabled"`
	Container    string          `json:"container"`
	CreatedAt    *time.Time      `json:"createdAt"`
	IntervalDays *int            `json:"intervalDays"`
	SPNs         []string        `json:"spns"`
	Allowed      []GmsaPrincipal `json:"allowed"`
	Protection
}

// GmsaList is active_directory.gmsa_list's result.
type GmsaList struct {
	Key   KdsKey `json:"key"`
	Items []Gmsa `json:"items"`
	More  bool   `json:"more"`
}

// GmsaChanged is the result of a change: what was there before, for the audit.
type GmsaChanged struct {
	Done            bool   `json:"done"`
	PreviousAllowed string `json:"previousAllowed"`
	PreviousSPNs    string `json:"previousSpns"`
}

// KdsCreated is the result of making the root key.
type KdsCreated struct {
	UsableAt *time.Time `json:"usableAt"`
}

func gmsaActions() []winmod.Action {
	list := read("gmsa_list", "List group managed service accounts", 120, rbac.PermADView)
	list.Decode, list.CountField, list.Freshness = winmod.Typed[GmsaList](), "items", 5*time.Minute

	allowed := winmod.Param{Name: "allowed", Type: winmod.Text, Pattern: allowedPattern, Max: 2600}
	spns := winmod.Param{Name: "spns", Type: winmod.Text, Pattern: spnsPattern, Max: 2000, AllowEmpty: true}
	required := allowed
	required.Required = true

	create := write("gmsa_create", "Create a group managed service account", 120, rbac.PermADManage, withCredential(
		winmod.Param{Name: "name", Type: winmod.Name, Required: true, Pattern: gmsaNamePattern, Max: 15},
		winmod.Param{Name: "dnsName", Type: winmod.Name, Pattern: hostNamePattern, Max: 253},
		required, spns,
		winmod.Param{Name: "intervalDays", Type: winmod.Int, Min: 1, Max: 365},
		winmod.Param{Name: "ou", Type: winmod.DN}))
	create.Decode, create.Confirm, create.Subject = winmod.Typed[Created](), true, "name"

	// Changing who may read the password hands out the account: it is
	// confirmed and stepped up like a change of a group's members.
	update := write("gmsa_update", "Change a service account", 120, rbac.PermADManage, withCredential(pID, allowed, spns))
	update.Decode, update.Destructive, update.Subject = winmod.Typed[GmsaChanged](), true, "id"
	update.AuditFromResult = []string{"previousAllowed", "previousSpns"}
	update.Check = func(params map[string]any) error {
		_, a := params["allowed"]
		_, s := params["spns"]
		if !a && !s {
			return apperr.Invalid("params.allowed", "Say what to change.")
		}
		return nil
	}

	del := write("gmsa_delete", "Delete a service account", 120, rbac.PermADManage, withCredential(pID))
	del.Decode, del.Destructive, del.Subject = winmod.Typed[Done](), true, "id"

	// The KDS root key belongs to the forest. The cmdlet takes no
	// credential, so none is asked for.
	key := write("gmsa_kds_create", "Create the forest's KDS root key", 120, rbac.PermADManage, []winmod.Param{
		{Name: "forest", Type: winmod.Name, Required: true, Pattern: hostNamePattern, Max: 253}})
	key.Decode, key.Destructive, key.Subject = winmod.Typed[KdsCreated](), true, "forest"

	return []winmod.Action{list, create, update, del, key}
}
