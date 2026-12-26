package activedirectory

import (
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Trust is one trust of the domain (ADR-0133). The flags are the directory's
// own; which of them matters depends on the kind.
type Trust struct {
	Partner string `json:"partner"`
	// Direction is "outbound" (this domain trusts the partner), "inbound"
	// (the partner trusts this domain), "both" or "disabled".
	Direction string `json:"direction"`
	// Kind is "forest", "external", "realm", "parent_child", "tree_root" or
	// "shortcut".
	Kind                    string `json:"kind"`
	Transitive              bool   `json:"transitive"`
	SelectiveAuthentication bool   `json:"selectiveAuthentication"`
	// Quarantined is SID filtering of an external trust; TreatAsExternal is a
	// forest trust whose filtering was relaxed to let SID history through.
	Quarantined     bool       `json:"quarantined"`
	TreatAsExternal bool       `json:"treatAsExternal"`
	CreatedAt       *time.Time `json:"createdAt"`
	ChangedAt       *time.Time `json:"changedAt"`
}

// TrustList is every trust of the controller's domain.
type TrustList struct {
	Domain string  `json:"domain"`
	Items  []Trust `json:"items"`
}

// TrustCheck is what verifying one trust found: "find_controller" (DNS and the
// network lead to a controller of the partner) and "secure_channel" (this
// controller can authenticate to the partner with the trust's password).
type TrustCheck struct {
	Partner           string  `json:"partner"`
	PartnerController string  `json:"partnerController"`
	Checks            []Check `json:"checks"`
}

// A trusted domain or realm by its DNS or NetBIOS name. The script only takes
// it to pick one of the directory's own trusts.
var trustNamePattern = regexp.MustCompile(`^[A-Za-z0-9_-]{1,63}(\.[A-Za-z0-9_-]{1,63})*$`)

// trustActions read the domain's trusts and check one (ADR-0133). There is no
// change here: a trust needs an administrator of both sides.
func trustActions() []winmod.Action {
	list := read("trust_list", "List trusts", 90, rbac.PermADView)
	list.Decode, list.CountField, list.Freshness = winmod.Typed[TrustList](), "items", 5*time.Minute

	verify := read("trust_verify", "Check a trust", 180, rbac.PermADView,
		winmod.Param{Name: "partner", Type: winmod.Name, Required: true, Pattern: trustNamePattern, Max: 255})
	verify.Decode = winmod.Typed[TrustCheck]()

	return []winmod.Action{list, verify}
}
