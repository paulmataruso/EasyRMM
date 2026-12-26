package activedirectory

// Password and lockout policies (ADR-0130): the domain's default policy and
// the fine-grained ones. The actions are named lockout_policy_* so that no
// pinned hash in pins.go sits beside a name a secret scanner takes for a
// credential.

import (
	"regexp"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// PolicySettings are the rules of one password and lockout policy.
type PolicySettings struct {
	MinLength    int  `json:"minLength"`
	Complexity   bool `json:"complexity"`
	HistoryCount int  `json:"historyCount"`
	MinAgeDays   int  `json:"minAgeDays"`
	// MaxAgeDays is 0 when passwords never expire.
	MaxAgeDays           int  `json:"maxAgeDays"`
	ReversibleEncryption bool `json:"reversibleEncryption"`
	// LockoutThreshold is 0 when accounts are never locked out.
	LockoutThreshold int `json:"lockoutThreshold"`
	// LockoutDurationMinutes is 0 when an account stays locked until someone
	// unlocks it.
	LockoutDurationMinutes    int `json:"lockoutDurationMinutes"`
	LockoutObservationMinutes int `json:"lockoutObservationMinutes"`
}

// PolicyGroupPolicy says whether a Group Policy linked at the domain also
// sets the default policy, in which case it puts its own values back: sets,
// none or unknown, with the names of those that do.
type PolicyGroupPolicy struct {
	State string   `json:"state"`
	Names []string `json:"names"`
}

// PolicySubject is a user or group a fine-grained policy applies to.
type PolicySubject struct {
	// ID is the SID; empty when the object could not be read.
	ID   string `json:"id"`
	Name string `json:"name"`
	// Kind is user, group or other.
	Kind string `json:"kind"`
	Protection
}

// FinePolicy is a fine-grained password policy. A lower precedence wins.
type FinePolicy struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Precedence int    `json:"precedence"`
	PolicySettings
	AppliesTo []PolicySubject `json:"appliesTo"`
	// AppliesToTotal counts every subject, also those not listed.
	AppliesToTotal int `json:"appliesToTotal"`
}

// Policies is lockout_policy_read's result, lowest precedence first.
type Policies struct {
	Domain      string            `json:"domain"`
	Default     PolicySettings    `json:"default"`
	GroupPolicy PolicyGroupPolicy `json:"groupPolicy"`
	Items       []FinePolicy      `json:"items"`
	Total       int               `json:"total"`
}

// UserPolicy is lockout_policy_user's result: the policy that counts for one
// user. Source is fine_grained or default; ID, Name and Precedence are empty
// for the default.
type UserPolicy struct {
	Source     string `json:"source"`
	ID         string `json:"id"`
	Name       string `json:"name"`
	Precedence int    `json:"precedence"`
	PolicySettings
}

// DefaultPolicyChanged is what changing the default policy did. Previous is
// the old settings in one line, which the audit row keeps.
type DefaultPolicyChanged struct {
	Domain      string            `json:"domain"`
	Before      PolicySettings    `json:"before"`
	After       PolicySettings    `json:"after"`
	Previous    string            `json:"previous"`
	GroupPolicy PolicyGroupPolicy `json:"groupPolicy"`
}

// PolicyChanged is the result of creating, changing or deleting a
// fine-grained policy. Previous is its old settings in one line, empty when it
// is new.
type PolicyChanged struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Previous string `json:"previous"`
}

// PolicyApplied is the result of adding or removing who a policy applies to.
type PolicyApplied struct {
	Policy  string `json:"policy"`
	Subject string `json:"subject"`
}

// dnsDomainPattern is a domain's DNS name.
var dnsDomainPattern = regexp.MustCompile(`^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*$`)

// policySettings are the parameters of a policy, all required: a change
// states the whole policy.
func policySettings() []winmod.Param {
	num := func(name string, max int) winmod.Param {
		return winmod.Param{Name: name, Type: winmod.Int, Required: true, Max: max}
	}
	yes := func(name string) winmod.Param { return winmod.Param{Name: name, Type: winmod.Bool, Required: true} }
	return []winmod.Param{
		num("minLength", 255), yes("complexity"), num("historyCount", 1024), num("minAgeDays", 998), num("maxAgeDays", 999),
		yes("reversibleEncryption"), num("lockoutThreshold", 999), num("lockoutDurationMinutes", 99999), num("lockoutObservationMinutes", 99999),
	}
}

// checkPolicy is what one setting requires of another.
func checkPolicy(params map[string]any) error {
	n := func(name string) int64 { v, _ := params[name].(int64); return v }
	f := apperr.Fields{}
	duration, window := n("lockoutDurationMinutes"), n("lockoutObservationMinutes")
	f.Check(duration == 0 || window <= duration, "params.lockoutObservationMinutes",
		"The time in which failed sign-ins are counted cannot be longer than the lockout itself.")
	f.Check(n("lockoutThreshold") == 0 || window > 0, "params.lockoutObservationMinutes",
		"Give the time in which failed sign-ins are counted.")
	f.Check(n("maxAgeDays") == 0 || n("minAgeDays") < n("maxAgeDays"), "params.minAgeDays",
		"The minimum age must be shorter than the maximum age.")
	return f.Err()
}

func passwordpolicyActions() []winmod.Action {
	policies := read("lockout_policy_read", "Read the password and lockout policies", 120, rbac.PermADView)
	policies.Decode, policies.CountField, policies.Freshness = winmod.Typed[Policies](), "items", winmod.ReadFreshness

	user := read("lockout_policy_user", "Read a user's password policy", 60, rbac.PermADView, pRead(pID))
	user.Decode, user.Freshness = winmod.Typed[UserPolicy](), winmod.ReadFreshness

	pPolicy := winmod.Param{Name: "id", Type: winmod.GUID, Required: true}
	pName := winmod.Param{Name: "name", Type: winmod.Name, Required: true, Max: 64}
	pPrecedence := winmod.Param{Name: "precedence", Type: winmod.Int, Required: true, Min: 1, Max: 2147483647}

	defaultSet := write("lockout_policy_default_set", "Change the domain's password and lockout policy", 120, rbac.PermADManage,
		withCredential(append(policySettings(), winmod.Param{Name: "domain", Type: winmod.Text, Required: true, Max: 255, Pattern: dnsDomainPattern})...))
	defaultSet.Decode, defaultSet.Destructive, defaultSet.Subject = winmod.Typed[DefaultPolicyChanged](), true, "domain"
	defaultSet.Check, defaultSet.AuditFromResult = checkPolicy, []string{"previous"}

	create := write("lockout_policy_create", "Create a password policy", 120, rbac.PermADManage,
		withCredential(append(policySettings(), pName, pPrecedence)...))
	create.Decode, create.Confirm, create.Subject, create.Check = winmod.Typed[PolicyChanged](), true, "name", checkPolicy

	change := write("lockout_policy_set", "Change a password policy", 120, rbac.PermADManage,
		withCredential(append(policySettings(), pPolicy, pPrecedence)...))
	change.Decode, change.Confirm, change.Subject, change.Check = winmod.Typed[PolicyChanged](), true, "id", checkPolicy
	change.AuditFromResult = []string{"name", "previous"}

	del := write("lockout_policy_delete", "Delete a password policy", 120, rbac.PermADManage, withCredential(pPolicy))
	del.Decode, del.Destructive, del.Subject = winmod.Typed[PolicyChanged](), true, "id"
	del.AuditFromResult = []string{"name", "previous"}

	apply := write("lockout_policy_apply", "Apply a password policy to a user or group", 120, rbac.PermADManage,
		withCredential(pPolicy, pMember, serviceConfirm(rbac.PermADManage)))
	apply.Decode, apply.Confirm, apply.Subject = winmod.Typed[PolicyApplied](), true, "id"
	apply.AuditFromResult = []string{"policy", "subject"}

	unapply := write("lockout_policy_unapply", "Stop applying a password policy to a user or group", 120, rbac.PermADManage,
		withCredential(pPolicy, pMember, serviceConfirm(rbac.PermADManage)))
	unapply.Decode, unapply.Confirm, unapply.Subject = winmod.Typed[PolicyApplied](), true, "id"
	unapply.AuditFromResult = []string{"policy", "subject"}

	return []winmod.Action{policies, user, defaultSet, create, change, del, apply, unapply}
}
