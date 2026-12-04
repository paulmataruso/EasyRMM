package fix

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

func keysOf(gs []Guard) []string {
	out := []string{}
	for _, g := range gs {
		out = append(out, g.Key)
	}
	return out
}

// The sign-in rights and last administrator guards belong to their own settings, not to the whole accounts module.
func TestGuardsOfSettings(t *testing.T) {
	for setting, want := range map[string][]string{
		"accounts-min-length":       {"lockout_exposed"},
		"accounts-deny-network":     {"lockout_exposed", "deny_logon"},
		"accounts-deny-batch":       {"lockout_exposed", "deny_logon"},
		"accounts-admin-disabled":   {"lockout_exposed", "last_admin"},
		"accounts-lockout-duration": {"lockout_exposed"},
	} {
		if got := keysOf(guardsOf("windows", "accounts", setting, false)); !slices.Equal(got, want) {
			t.Errorf("%s: %v, want %v", setting, got, want)
		}
	}
	if got := guardsOf("linux", "accounts", "accounts-deny-network", false); len(got) != 0 {
		t.Errorf("linux: %v", got)
	}
	for _, k := range []string{"deny_logon", "last_admin"} {
		if !slices.Contains(GuardKeys(), k) {
			t.Errorf("%s is not a guard key", k)
		}
	}
}

func guardItem(dev uuid.UUID, setting string) loaded {
	r := &itemRow{applyRef: json.RawMessage(`{"settings":["` + setting + `"]}`)}
	r.ID, r.DeviceID, r.DeviceName, r.Title, r.Platform = uuid.New(), dev, "HQ-WIN", setting, "windows"
	return loaded{itemRow: r}
}

// One guard's switch covers every item it is offered to; guards of other settings in the module do not tie them.
func TestCheckLiftsPerGuard(t *testing.T) {
	dev := uuid.New()
	deny, admin, minLen := guardItem(dev, "accounts-deny-network"), guardItem(dev, "accounts-admin-disabled"), guardItem(dev, "accounts-min-length")
	typed := Agreement{Agreed: true, Typed: "hq-win"}
	lift := func(it loaded, keys ...string) map[string][]string { return map[string][]string{it.ID.String(): keys} }

	// Lifting the sign-in guard for the deny item and nothing for the others is fine.
	if err := checkLifts([]loaded{deny, admin, minLen}, lift(deny, "deny_logon"), typed); err != nil {
		t.Errorf("a lift of one setting's guard: %v", err)
	}
	// A guard offered to two items must be lifted for both.
	deny2 := guardItem(dev, "accounts-deny-rdp")
	if err := checkLifts([]loaded{deny, deny2}, lift(deny, "deny_logon"), typed); err == nil {
		t.Error("deny_logon lifted for one of two items it holds")
	}
	both := map[string][]string{deny.ID.String(): {"deny_logon"}, deny2.ID.String(): {"deny_logon"}}
	if err := checkLifts([]loaded{deny, deny2}, both, typed); err != nil {
		t.Errorf("deny_logon for both: %v", err)
	}
	// A guard of one setting is not offered to another.
	if err := checkLifts([]loaded{minLen}, lift(minLen, "last_admin"), typed); err == nil {
		t.Error("last_admin lifted on a setting it does not hold")
	}
	// A lift needs the computer's name.
	if err := checkLifts([]loaded{admin}, lift(admin, "last_admin"), Agreement{Agreed: true}); err == nil {
		t.Error("a lift without the name")
	}
	if err := checkLifts([]loaded{admin}, lift(admin, "last_admin"), typed); err != nil {
		t.Errorf("last_admin with the name: %v", err)
	}
}

// A security template setting on a controller says where it is set; a setting the queue writes another way says nothing.
func TestTemplateBlock(t *testing.T) {
	for id, want := range map[string]string{
		"accounts-min-length":       "Account Policies > Password Policy > Minimum password length",
		"accounts-lockout-duration": "Account Lockout Policy > Account lockout duration",
		"accounts-deny-network":     "User Rights Assignment > Deny access to this computer from the network",
		"accounts-admin-disabled":   "Security Options > Accounts: Administrator account status",
		"accounts-rename-guest":     "Security Options > Accounts: Rename guest account",
	} {
		if got := templateBlock(id); !strings.Contains(got, want) || !strings.Contains(got, "Group Policy Management") {
			t.Errorf("%s: %q", id, got)
		}
	}
	for _, id := range []string{"autoplay-autorun", "dc-kerberos-types", "nonexistent"} {
		if got := templateBlock(id); got != "" {
			t.Errorf("%s: %q", id, got)
		}
	}
}

// A rename item needs a valid new name, other items take none, and a name for an item outside the request is refused.
func TestCheckNames(t *testing.T) {
	dev := uuid.New()
	ren, other := guardItem(dev, "accounts-rename-admin"), guardItem(dev, "accounts-min-length")
	name := func(it loaded, n string) map[string]string { return map[string]string{it.ID.String(): n} }
	if err := checkNames([]loaded{ren}, name(ren, "localadm1")); err != nil {
		t.Errorf("a good name: %v", err)
	}
	for _, bad := range []string{"", "Administrator", "a;b", "abcdefghijklmnopqrstu"} {
		if err := checkNames([]loaded{ren}, name(ren, bad)); err == nil {
			t.Errorf("%q was taken", bad)
		}
	}
	if err := checkNames([]loaded{other}, name(other, "x")); err == nil {
		t.Error("a name for a setting that takes none")
	}
	if err := checkNames([]loaded{ren}, map[string]string{ren.ID.String(): "ok1", uuid.NewString(): "x"}); err == nil {
		t.Error("a name for an item outside the request")
	}
	var o jobs.HardeningOptions
	ren.NewName = "localadm1"
	renameOptions([]loaded{ren}, &o)
	if o.RenameAdmin != "localadm1" {
		t.Errorf("options %+v", o)
	}
}
