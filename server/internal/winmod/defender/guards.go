package defender

import (
	"encoding/json"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// ownerText is what the server says when a stored read names who owns a
// setting. It matches the scripts' own refusal, which stays the last guard.
var ownerText = map[string]string{
	"group_policy":          "This is managed by Group Policy on the computer, so it is not changed from here.",
	"mdm":                   "This is managed by device management (Intune), so it is not changed from here.",
	"defender_for_endpoint": "This is managed by Defender for Endpoint, so it is not changed from here.",
	"configmgr":             "This is managed by Configuration Manager, so it is not changed from here.",
	"tamper_protection":     "Tamper Protection is on and blocks this change; change it in the Windows Security app, Intune or the Defender portal.",
}

// managedByPolicy is ADR-0074's 409: the setting has an owner. An owner the
// read could not tell (unknown_owner) is writable with a warning, never a refusal.
func managedByPolicy(owner *string) error {
	if owner == nil {
		return nil
	}
	msg, ok := ownerText[*owner]
	if !ok {
		return nil
	}
	return apperr.Conflict("managed_by_policy", msg)
}

func decodeSnapshot[T any](look winmod.SnapshotLookup, action string) (T, bool) {
	var v T
	data, ok := look(action, freshFor)
	if !ok || json.Unmarshal(data, &v) != nil {
		return v, false
	}
	return v, true
}

// guardPreference refuses a preference whose last read (at most five minutes
// old) names an owner. With no such read the script decides on the computer.
func guardPreference(look winmod.SnapshotLookup, p map[string]any) error {
	name, _ := p["field"].(string)
	prefs, ok := decodeSnapshot[Preferences](look, "defender.preferences_read")
	if !ok {
		return nil
	}
	for _, f := range prefs.Fields {
		if f.Name == name {
			return managedByPolicy(f.ManagedBy)
		}
	}
	return nil
}

// guardASR refuses a rule whose last read names an owner.
func guardASR(look winmod.SnapshotLookup, p map[string]any) error {
	id, _ := p["id"].(string)
	rules, ok := decodeSnapshot[ASRRead](look, "defender.asr_read")
	if !ok {
		return nil
	}
	for _, r := range rules.Rules {
		if r.ID == id {
			return managedByPolicy(r.ManagedBy)
		}
	}
	return nil
}

// guardTamper refuses a change Tamper Protection locks outright (exclusions)
// when the last protection-settings read says it is on.
func guardTamper(look winmod.SnapshotLookup, _ map[string]any) error {
	prefs, ok := decodeSnapshot[Preferences](look, "defender.preferences_read")
	if ok && prefs.TamperProtected != nil && *prefs.TamperProtected {
		owner := "tamper_protection"
		return managedByPolicy(&owner)
	}
	return nil
}
