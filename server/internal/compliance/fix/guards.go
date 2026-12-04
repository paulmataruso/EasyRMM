package fix

import (
	"slices"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

// Guard is a lock-out guard of the Windows hardening script that a typed agreement may lift, item by item
// (ADR-0078, "Lock-out guards"). The guards stay the default: a fix lifts none unless the person names it, for
// that item, and types the computer's name. What the guard held back is then done, and the lifted guard is
// recorded with the agreement and the audit event.
type Guard struct {
	Key   string `json:"key"`
	Title string `json:"title"`
	// Lifts says what the change does once the guard is lifted, in the words the agreement shows.
	Lifts string `json:"lifts"`
	// module is the hardening module the guard belongs to; "" is the whole job. The option it sets is in apply.
	module string
	apply  func(*jobs.HardeningOptions)
	// dcOnly offers the guard only on a computer that holds the Active Directory role.
	dcOnly bool
	// settings, when set, limit the guard to these settings of its module: the option is the module's switch, but
	// only these settings are held by it.
	settings []string
}

// denyLogonSettings are the settings the sign-in rights guard holds.
var denyLogonSettings = []string{"accounts-deny-network", "accounts-deny-interactive", "accounts-deny-rdp", "accounts-deny-service", "accounts-deny-batch"}

// guardTable lists the guards that can be lifted. Each is a switch the hardening script already has; the table only
// ties it to the settings it can touch.
var guardTable = []Guard{
	{Key: "ports_checked", Title: "The firewall two-step", module: "firewall",
		Lifts: "The firewall is changed without waiting for the ports in use to be harvested and confirmed. A port the computer needs may be blocked and cut access that depends on it.",
		apply: func(o *jobs.HardeningOptions) { o.PortsChecked = true }},
	{Key: "lockout_exposed", Title: "The account lockout exposure guard", module: "accounts",
		Lifts: "An account lockout is set even where failed sign-ins from public addresses were seen. Someone outside can then lock accounts out on purpose.",
		apply: func(o *jobs.HardeningOptions) { o.LockoutExposed = true }},
	{Key: "deny_logon", Title: "The sign-in rights guard", module: "accounts", settings: denyLogonSettings,
		Lifts: "A deny sign-in right is set even where it names an account that is the only way in: the Administrators group, SYSTEM, the agent's account, the only enabled administrator, or every local account. Remote management can stop working and no one may be able to sign in.",
		apply: func(o *jobs.HardeningOptions) { o.DenyLogonRisk = true }},
	{Key: "last_admin", Title: "The last administrator guard", module: "accounts", settings: []string{"accounts-admin-disabled"},
		Lifts: "The built-in Administrator account is disabled even where no other enabled account is an administrator. No one may then be able to administer the computer.",
		apply: func(o *jobs.HardeningOptions) { o.LastAdminRisk = true }},
	{Key: "domain_controller", Title: "The domain controller refusal", dcOnly: true,
		Lifts: "A change is made on a domain controller, where it can affect every computer and person that signs in to the domain.",
		apply: func(o *jobs.HardeningOptions) { o.DomainController = true }},
}

// renameOption is the hardening option that carries a rename item's new name, or "" for any other item.
func (r *itemRow) renameOption() string {
	sid, _ := r.setting()
	switch sid {
	case "accounts-rename-admin":
		return "admin"
	case "accounts-rename-guest":
		return "guest"
	}
	return ""
}

// checkNames holds a request's new names to the rules: a rename item needs a valid name, and nothing else takes one.
// Renaming is always allowed (ADR-0073, amended 2026-12-04); the name is in the audit row with the job's options.
func checkNames(items []loaded, names map[string]string) error {
	f := apperr.Fields{}
	for _, it := range items {
		name := strings.TrimSpace(names[it.ID.String()])
		switch it.renameOption() {
		case "":
			f.Check(name == "", "names", "A new name was given for "+it.Title+", which does not take one.")
		default:
			old := map[string]string{"admin": "Administrator", "guest": "Guest"}[it.renameOption()]
			f.Check(jobs.ValidAccountName(name) && name != old, "names", "Give a new name for "+it.Title+" of 1 to 20 letters, digits, spaces, dots, dashes or underscores, other than "+old+".")
		}
	}
	for id := range names {
		f.Check(slices.ContainsFunc(items, func(it loaded) bool { return it.ID.String() == id }), "names", "A name was given for an item that is not in this request.")
	}
	return f.Err()
}

// renameOptions are the job options a computer's rename items set.
func renameOptions(group []loaded, o *jobs.HardeningOptions) {
	for _, it := range group {
		switch it.renameOption() {
		case "admin":
			o.RenameAdmin = it.NewName
		case "guest":
			o.RenameGuest = it.NewName
		}
	}
}

// GuardKeys are the keys a lift may name.
func GuardKeys() []string {
	out := make([]string, len(guardTable))
	for i, g := range guardTable {
		out[i] = g.Key
	}
	return out
}

func guardByKey(key string) (Guard, bool) {
	for _, g := range guardTable {
		if g.Key == key {
			return g, true
		}
	}
	return Guard{}, false
}

// guardsOf are the guards that can be lifted for a setting of a Windows computer.
func guardsOf(platform, module, setting string, isDC bool) []Guard {
	if platform != "windows" {
		return []Guard{}
	}
	out := []Guard{}
	for _, g := range guardTable {
		if (g.module == "" || g.module == module) && (!g.dcOnly || isDC) && (len(g.settings) == 0 || slices.Contains(g.settings, setting)) {
			out = append(out, g)
		}
	}
	return out
}

// guardsFor are the guards of an item.
func (r *itemRow) guardsFor() []Guard {
	if r.winmodAction() != "" {
		return []Guard{}
	}
	if sid, _ := r.setting(); sid != "" {
		module, _ := jobs.WindowsSettingModule(sid)
		return guardsOf(r.Platform, module, sid, r.isDC)
	}
	return []Guard{}
}

// checkLifts holds a request's lifts to the rules: each key names a guard that applies to that item; a lift needs
// the computer's name typed (whatever the tier); and items of one computer that a guard's switch covers lift it
// alike, because a switch of the script applies to its whole module (or the whole job), not to one setting.
func checkLifts(items []loaded, lifts map[string][]string, a Agreement) error {
	f := apperr.Fields{}
	lifting := false
	type key struct{ dev, module, guard string }
	seen := map[key]bool{}
	for _, it := range items {
		keys := normalizeLifts(lifts[it.ID.String()])
		offered := it.guardsFor()
		for _, k := range keys {
			ok := slices.ContainsFunc(offered, func(g Guard) bool { return g.Key == k })
			f.Check(ok, "lifts", "That guard does not apply to "+it.Title+" on "+it.DeviceName+".")
			lifting = true
		}
		for _, g := range offered {
			kk := key{it.DeviceID.String(), g.module, g.Key}
			lifted := slices.Contains(keys, g.Key)
			if prev, ok := seen[kk]; ok && prev != lifted {
				f.Add("lifts", "Computer "+it.DeviceName+" has items that one guard holds together. The guard applies to all of them, so lift it for all of them or none.")
			}
			seen[kk] = lifted
		}
	}
	for id := range lifts {
		f.Check(slices.ContainsFunc(items, func(it loaded) bool { return it.ID.String() == id }), "lifts", "A guard was named for an item that is not in this request.")
	}
	if lifting {
		typed := strings.TrimSpace(a.Typed)
		f.Check(typed != "", "typed", "Type the computer's name to lift a guard.")
		for _, it := range items {
			if len(lifts[it.ID.String()]) > 0 && typed != "" {
				f.Check(strings.EqualFold(typed, it.DeviceName), "typed", "A guard is lifted on one computer at a time: the name typed is not "+it.DeviceName+".")
			}
		}
	}
	return f.Err()
}

func normalizeLifts(keys []string) []string {
	out := slices.Clone(keys)
	if out == nil {
		out = []string{}
	}
	slices.Sort(out)
	return slices.Compact(out)
}

// liftOptions are the job options of the guards an apply or undo lifts for a computer's items.
func liftOptions(group []loaded, lifts map[string][]string) jobs.HardeningOptions {
	var o jobs.HardeningOptions
	renameOptions(group, &o)
	for _, it := range group {
		for _, k := range lifts[it.ID.String()] {
			if g, ok := guardByKey(k); ok {
				g.apply(&o)
			}
		}
	}
	return o
}
