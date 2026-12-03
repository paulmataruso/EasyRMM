package grouppolicy

import (
	"encoding/hex"
	"regexp"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Registry-based settings (ADR-0083, section 3; slice 2): a policy setting is written with Set-GPRegistryValue and
// returned to Not Configured with Remove-GPRegistryValue, a registry preference with Set-GPPrefRegistryValue and
// Remove-GPPrefRegistryValue. These are Microsoft's own cmdlets: they write Registry.pol or the preference file and raise
// the version numbers themselves. Nothing here names a version or a file.

var (
	regScopes = []string{"computer", "user"}
	// RegTypes are the registry types the cmdlets write for a policy; a preference writes the same ones.
	RegTypes     = []string{"String", "ExpandString", "Binary", "DWord", "MultiString", "QWord"}
	prefActions  = []string{"Create", "Replace", "Update", "Delete"}
	regKeyRe     = regexp.MustCompile(`^(HKLM|HKCU)(\\[^\\/<>|"*?:]+)+$`)
	regNameRe    = regexp.MustCompile(`^[^\\/<>|"*?]{1,259}$`)
	hexRe        = regexp.MustCompile(`^([0-9A-Fa-f]{2})*$`)
	pRegScope    = winmod.Param{Name: "scope", Type: winmod.Enum, Required: true, Values: regScopes}
	pRegKey      = winmod.Param{Name: "key", Type: winmod.Text, Required: true, Min: 6, Max: 1000, Pattern: regKeyRe, Check: checkRegKey}
	pRegName     = winmod.Param{Name: "valueName", Type: winmod.Text, Required: true, Min: 1, Max: 259, Pattern: regNameRe}
	pRegType     = winmod.Param{Name: "type", Type: winmod.Enum, Values: RegTypes}
	pRegValue    = winmod.Param{Name: "value", Type: winmod.Text, Max: 2000, AllowEmpty: true}
	pRegDisable  = winmod.Param{Name: "disable", Type: winmod.Bool}
	pPrefActions = winmod.Param{Name: "action", Type: winmod.Enum, Required: true, Values: prefActions}
)

// checkRegKey bounds a key's depth and each part's length (the pattern cannot: the regular expression engine caps repeats).
func checkRegKey(k string) string {
	parts := strings.Split(k, "\\")
	if len(parts) > 17 {
		return "A key can be 16 levels deep at most."
	}
	for _, p := range parts[1:] {
		if len(p) > 255 {
			return "A key's name is at most 255 characters."
		}
	}
	return ""
}

// MultiSeparator joins the items of a multi-string value in a parameter (a parameter cannot hold a line break).
const MultiSeparator = "|"

// ValidateRegValue says why a value does not suit its registry type, or returns nil. The scripts cast the text, so the
// server refuses what the cast would throw on, before a job exists.
func ValidateRegValue(typ, val string) error {
	bad := func(msg string) error { return apperr.Invalid("params.value", msg) }
	switch typ {
	case "DWord":
		if _, err := strconv.ParseUint(val, 10, 32); err != nil {
			return bad("A DWord is a whole number from 0 to 4294967295.")
		}
	case "QWord":
		if _, err := strconv.ParseUint(val, 10, 64); err != nil {
			return bad("A QWord is a whole number from 0 to 18446744073709551615.")
		}
	case "Binary":
		if !hexRe.MatchString(val) {
			return bad("Binary data is written as hexadecimal pairs, for example 0A1B.")
		}
		if _, err := hex.DecodeString(val); err != nil {
			return bad("Binary data is written as hexadecimal pairs, for example 0A1B.")
		}
	case "MultiString":
		if val == "" {
			return nil
		}
		for _, item := range strings.Split(val, MultiSeparator) {
			if item == "" {
				return bad("A list value cannot hold an empty item.")
			}
		}
	case "String", "ExpandString":
	default:
		return apperr.Invalid("params.type", "Use one of: "+strings.Join(RegTypes, ", ")+".")
	}
	return nil
}

// guardRegistry is the guard of a registry change: the Default-policy rules first, then the hive that goes with the scope
// and, unless the change removes or disables, a value that suits its type.
func guardRegistry(action string) func(map[string]any) error {
	base := guard(action)
	return func(p map[string]any) error {
		if err := base(p); err != nil {
			return err
		}
		scope, _ := p["scope"].(string)
		key, _ := p["key"].(string)
		want := "HKLM\\"
		if scope == "user" {
			want = "HKCU\\"
		}
		if !strings.HasPrefix(strings.ToUpper(key), want) {
			return apperr.Invalid("params.key", "A computer setting is under HKLM and a user setting is under HKCU.")
		}
		switch action {
		case "reg_set", "pref_set":
			if d, _ := p["disable"].(bool); d && action == "reg_set" {
				if _, has := p["type"]; has {
					return apperr.Invalid("params.type", "A disabled policy has no value.")
				}
				return nil
			}
			if a, _ := p["action"].(string); action == "pref_set" && a == "Delete" {
				return nil
			}
			typ, ok := p["type"].(string)
			if !ok {
				return apperr.Invalid("params.type", "Say what type the value is.")
			}
			val, _ := p["value"].(string)
			if _, has := p["value"]; !has {
				return apperr.Invalid("params.value", "Give the value.")
			}
			return ValidateRegValue(typ, val)
		}
		return nil
	}
}

func registryActions() []winmod.Action {
	list := read("reg_list", "List the registry policies under a key", 120, pID, pRegScope, pRegKey)
	list.Decode, list.CountField = winmod.Typed[RegList](), "entries"

	set := write("reg_set", "Set a registry policy", 120, rbac.PermGPOManage,
		change(pID, pRegScope, pRegKey, pRegName, pRegType, pRegValue, pRegDisable))
	set.Check = guardRegistry("reg_set")

	remove := write("reg_remove", "Return a registry policy to Not Configured", 120, rbac.PermGPOManage,
		change(pID, pRegScope, pRegKey, pRegName))
	remove.Check = guardRegistry("reg_remove")

	prefSet := write("pref_set", "Set a registry preference", 120, rbac.PermGPOManage,
		change(pID, pRegScope, pRegKey, pRegName, pRegType, pRegValue, pPrefActions))
	prefSet.Check = guardRegistry("pref_set")

	prefRemove := write("pref_remove", "Remove a registry preference", 120, rbac.PermGPOManage,
		change(pID, pRegScope, pRegKey, pRegName))
	prefRemove.Check = guardRegistry("pref_remove")

	return []winmod.Action{list, set, remove, prefSet, prefRemove}
}
