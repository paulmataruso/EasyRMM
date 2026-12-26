package activedirectory

import (
	"encoding/json"
	"strings"
	"testing"
)

const settingsSample = `"minLength":14,"complexity":true,"historyCount":24,"minAgeDays":1,"maxAgeDays":0,"reversibleEncryption":false,"lockoutThreshold":5,"lockoutDurationMinutes":30,"lockoutObservationMinutes":30`

func passwordpolicySamples() map[string]string {
	groupPolicy := `"groupPolicy":{"state":"sets","names":["Default Domain Policy"]}`
	changed := `{"id":"7b0d8c2e-52b4-4a71-9d0a-4a3a8f1f7c11","name":"Admins","previous":"precedence=1"}`
	applied := `{"policy":"Admins","subject":"Sales"}`
	return map[string]string{
		"lockout_policy_read":        `{"domain":"corp.test","default":{` + settingsSample + `},` + groupPolicy + `,"items":[{"id":"7b0d8c2e-52b4-4a71-9d0a-4a3a8f1f7c11","name":"Admins","precedence":1,` + settingsSample + `,"appliesTo":[{"id":"S-1-5-21-1-2-3-1105","name":"Sales","kind":"group","protection":"none","reason":""}],"appliesToTotal":1}],"total":1}`,
		"lockout_policy_user":        `{"source":"default","id":"","name":"","precedence":0,` + settingsSample + `}`,
		"lockout_policy_default_set": `{"domain":"corp.test","before":{` + settingsSample + `},"after":{` + settingsSample + `},"previous":"minLength=14",` + groupPolicy + `}`,
		"lockout_policy_create":      changed,
		"lockout_policy_set":         changed,
		"lockout_policy_delete":      changed,
		"lockout_policy_apply":       applied,
		"lockout_policy_unapply":     applied,
	}
}

func policyParams(over map[string]any) json.RawMessage {
	m := map[string]any{
		"name": "Admins", "precedence": 10, "minLength": 14, "complexity": true, "historyCount": 24, "minAgeDays": 1, "maxAgeDays": 90,
		"reversibleEncryption": false, "lockoutThreshold": 5, "lockoutDurationMinutes": 30, "lockoutObservationMinutes": 30,
	}
	for k, v := range over {
		if v == nil {
			delete(m, k)
			continue
		}
		m[k] = v
	}
	b, _ := json.Marshal(m)
	return b
}

func TestPolicyRanges(t *testing.T) {
	create, _ := catalog(t).Lookup("active_directory.lockout_policy_create")
	for name, over := range map[string]map[string]any{
		"the shortest":                  {"minLength": 0, "historyCount": 0, "minAgeDays": 0, "precedence": 1},
		"never expires":                 {"maxAgeDays": 0, "minAgeDays": 30},
		"no lockout":                    {"lockoutThreshold": 0, "lockoutObservationMinutes": 0},
		"locked until unlocked":         {"lockoutDurationMinutes": 0, "lockoutObservationMinutes": 99999},
		"window as long as the lockout": {"lockoutDurationMinutes": 15, "lockoutObservationMinutes": 15},
	} {
		if _, err := create.Validate(policyParams(over)); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	for name, over := range map[string]map[string]any{
		"length over 255":          {"minLength": 256},
		"negative length":          {"minLength": -1},
		"precedence 0":             {"precedence": 0},
		"history over 1024":        {"historyCount": 1025},
		"window over the lockout":  {"lockoutDurationMinutes": 10, "lockoutObservationMinutes": 11},
		"lockout without a window": {"lockoutObservationMinutes": 0},
		"minimum age not shorter":  {"minAgeDays": 90, "maxAgeDays": 90},
		"a setting left out":       {"complexity": nil},
		"a name with a quote":      {"name": `a"b`},
	} {
		if _, err := create.Validate(policyParams(over)); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

// Changing the domain's policy and deleting one ask for a step-up; every other
// change is confirmed; a policy is applied only to an ordinary user or group.
func TestPolicyActionsAreGuarded(t *testing.T) {
	c := catalog(t)
	for name, stepUp := range map[string]bool{"default_set": true, "delete": true, "create": false, "set": false, "apply": false, "unapply": false} {
		a, ok := c.Lookup("active_directory.lockout_policy_" + name)
		if !ok || !a.Changes || !a.NeedsConfirm() || a.NeedsStepUp() != stepUp {
			t.Errorf("%s: found %v, confirm %v, step-up %v", name, ok, a.NeedsConfirm(), a.NeedsStepUp())
		}
	}
	for _, name := range []string{"set", "delete", "apply", "unapply"} {
		if !strings.Contains(scriptOf(t, "lockout_policy_"+name), "$set = Get-ProtectedSet $c") {
			t.Errorf("%s does not read the protected set", name)
		}
	}
	apply, _ := c.Lookup("active_directory.lockout_policy_apply")
	if _, err := apply.Validate(json.RawMessage(`{"id":"7b0d8c2e-52b4-4a71-9d0a-4a3a8f1f7c11","member":"S-1-5-21-1-2-3-513"}`)); err == nil {
		t.Error("Domain Users was accepted")
	}
}
