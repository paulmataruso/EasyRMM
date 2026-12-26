package activedirectory

import (
	"encoding/json"
	"slices"
	"testing"
)

// Every change to sites, subnets and site links reaches the whole forest: a step-up, a typed confirmation, and what it
// was and is in the audit.
func TestSiteChangesAskForAStepUpAndAreAudited(t *testing.T) {
	for _, a := range sitesActions() {
		if !a.Changes {
			continue
		}
		if !a.NeedsStepUp() || a.Subject == "" || !slices.Equal(a.AuditFromResult, []string{"before", "after"}) {
			t.Errorf("%s: step-up=%v subject=%q audit=%v", a.Name, a.NeedsStepUp(), a.Subject, a.AuditFromResult)
		}
	}
}

func TestSiteParameters(t *testing.T) {
	c := catalog(t)
	try := func(action string, params map[string]any) error {
		a, ok := c.Lookup("active_directory." + action)
		if !ok {
			t.Fatalf("no action %s", action)
		}
		in, _ := json.Marshal(params)
		_, err := a.Validate(in)
		return err
	}
	for cidr, ok := range map[string]bool{
		"198.51.100.0/24": true, "10.0.0.0/8": true, "203.0.113.7/32": true, "2001:db8::/48": true, "fd00:12::/64": true,
		"198.51.100.1/24": false, "198.51.100.0": false, "198.51.100.0/33": false, "0.0.0.0/0": false, "2001:DB8::/48": false,
		"2001:db8:0::/48": false, "::ffff:192.0.2.0/120": false, "fe80::%1/64": false, "a/8": false, "198.51.100.0/24;x": false,
	} {
		if got := try("subnet_create", map[string]any{"cidr": cidr, "site": "HQ"}) == nil; got != ok {
			t.Errorf("subnet %q: accepted=%v", cidr, got)
		}
	}
	// An existing subnet is named as the directory has it, canonical or not.
	if err := try("subnet_delete", map[string]any{"cidr": "2001:DB8::/48"}); err != nil {
		t.Errorf("deleting an existing subnet: %v", err)
	}
	for name, ok := range map[string]bool{"HQ": true, "North-2": true, "a": true, "-x": false, "x-": false, "two words": false, "a.b": false, "a_b": false, "x,y": false} {
		if got := try("site_create", map[string]any{"name": name, "link": "DEFAULTIPSITELINK"}) == nil; got != ok {
			t.Errorf("new site %q: accepted=%v", name, got)
		}
	}
	for _, tc := range []struct {
		params map[string]any
		ok     bool
	}{
		{map[string]any{"cost": 50}, true},
		{map[string]any{"intervalMinutes": 15}, true},
		{map[string]any{"intervalMinutes": 10080}, true},
		{map[string]any{"sites": "HQ,North"}, true},
		{map[string]any{}, false},
		{map[string]any{"cost": 0}, false},
		{map[string]any{"intervalMinutes": 20}, false},
		{map[string]any{"intervalMinutes": 10095}, false},
		{map[string]any{"sites": "HQ"}, false},
		{map[string]any{"sites": "HQ,hq"}, false},
		{map[string]any{"sites": "HQ, North"}, false},
		{map[string]any{"sites": "HQ,,North"}, false},
	} {
		tc.params["link"] = "DEFAULTIPSITELINK"
		if got := try("sitelink_set", tc.params) == nil; got != tc.ok {
			t.Errorf("site link %v: accepted=%v", tc.params, got)
		}
	}
}
