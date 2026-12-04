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
}

// guardTable lists the guards that can be lifted. Each is a switch the hardening script already has; the table only
// ties it to the settings it can touch.
var guardTable = []Guard{
	{Key: "ports_checked", Title: "The firewall two-step", module: "firewall",
		Lifts: "The firewall is changed without waiting for the ports in use to be harvested and confirmed. A port the computer needs may be blocked and cut access that depends on it.",
		apply: func(o *jobs.HardeningOptions) { o.PortsChecked = true }},
	{Key: "lockout_exposed", Title: "The account lockout exposure guard", module: "accounts",
		Lifts: "An account lockout is set even where failed sign-ins from public addresses were seen. Someone outside can then lock accounts out on purpose.",
		apply: func(o *jobs.HardeningOptions) { o.LockoutExposed = true }},
	{Key: "domain_controller", Title: "The domain controller refusal", dcOnly: true,
		Lifts: "A change is made on a domain controller, where it can affect every computer and person that signs in to the domain.",
		apply: func(o *jobs.HardeningOptions) { o.DomainController = true }},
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
func guardsOf(platform, module string, isDC bool) []Guard {
	if platform != "windows" {
		return []Guard{}
	}
	out := []Guard{}
	for _, g := range guardTable {
		if (g.module == "" || g.module == module) && (!g.dcOnly || isDC) {
			out = append(out, g)
		}
	}
	return out
}

// guardsFor are the guards of an item.
func (r *itemRow) guardsFor() []Guard {
	if sid, _ := r.setting(); sid != "" {
		module, _ := jobs.WindowsSettingModule(sid)
		return guardsOf(r.Platform, module, r.isDC)
	}
	return []Guard{}
}

// checkLifts holds a request's lifts to the rules: each key names a guard that applies to that item; a lift needs
// the computer's name typed (whatever the tier); and items of one computer that share a module lift the same
// guards, because a switch of the script applies to its whole module, not to one setting.
func checkLifts(items []loaded, lifts map[string][]string, a Agreement) error {
	f := apperr.Fields{}
	lifting := false
	type key struct{ dev, module string }
	seen := map[key][]string{}
	for _, it := range items {
		keys := normalizeLifts(lifts[it.ID.String()])
		for _, k := range keys {
			ok := slices.ContainsFunc(it.guardsFor(), func(g Guard) bool { return g.Key == k })
			f.Check(ok, "lifts", "That guard does not apply to "+it.Title+" on "+it.DeviceName+".")
			lifting = true
		}
		module := ""
		if sid, _ := it.setting(); sid != "" {
			module, _ = jobs.WindowsSettingModule(sid)
		}
		kk := key{it.DeviceID.String(), module}
		if prev, ok := seen[kk]; ok && !slices.Equal(prev, keys) {
			f.Add("lifts", "Computer "+it.DeviceName+" has items of one group of settings that lift different guards. The guard applies to the whole group, so lift it for all of them or none.")
		}
		seen[kk] = keys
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
	for _, it := range group {
		for _, k := range lifts[it.ID.String()] {
			if g, ok := guardByKey(k); ok {
				g.apply(&o)
			}
		}
	}
	return o
}
