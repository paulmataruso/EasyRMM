package grouppolicy

import (
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// AppLocker in a GPO (ADR-0083 amendment 43). Microsoft's AppLocker cmdlets read and write a GPO's policy by the GPO's LDAP path, so
// nothing writes a file under SYSVOL. The scripts change the policy's XML with the XML object model, one rule or one collection's mode at a
// time, and refuse a change that would block everything in a collection. The server checks every value by a pattern before a job exists.

// AppLockerCollection is the enforcement mode and rule count of one rule collection.
type AppLockerCollection struct {
	Collection string `json:"collection"`
	Mode       string `json:"mode"`
	Rules      int    `json:"rules"`
}

// AppLockerRule is one rule of a policy as the console lists it.
type AppLockerRule struct {
	Collection  string `json:"collection"`
	ID          string `json:"id"`
	Name        string `json:"name"`
	Description string `json:"description"`
	SID         string `json:"sid"`
	Action      string `json:"action"`
	Kind        string `json:"kind"`
	Condition   string `json:"condition"`
}

// AppLockerList is group_policy.applocker_list's result. SHA256 is the hash of the policy's text; a change names it, so a change refuses
// when someone changed the policy since.
type AppLockerList struct {
	GPOID       string                `json:"gpoId"`
	Found       bool                  `json:"found"`
	SHA256      string                `json:"sha256"`
	Collections []AppLockerCollection `json:"collections"`
	Rules       []AppLockerRule       `json:"rules"`
	Truncated   bool                  `json:"truncated"`
}

var (
	alCollections = []string{"Exe", "Msi", "Script", "Dll", "Appx"}
	alVersionRe   = regexp.MustCompile(`^(\*|\d{1,5}(\.\d{1,5}){0,3})$`)
	alPathRe      = regexp.MustCompile(`^[^"<>|\x00-\x1f]{1,260}$`)
	alPublisherRe = regexp.MustCompile(`^[^"<>\x00-\x1f]{1,512}$`)
	alProductRe   = regexp.MustCompile(`^[^"<>\x00-\x1f]{1,256}$`)
	alHashRe      = regexp.MustCompile(`^0x[0-9A-Fa-f]{64}$`)
	alFileRe      = regexp.MustCompile(`^[^"<>|*?/\\\x00-\x1f]{1,255}$`)
)

func guardAppLockerRule(p map[string]any) error {
	if err := guard("applocker_rule_set")(p); err != nil {
		return err
	}
	need := map[string][]string{
		"path":      {"path"},
		"publisher": {"publisherName", "productName", "binaryName", "lowVersion", "highVersion"},
		"hash":      {"hashData", "sourceFileName", "sourceFileLength"},
	}
	kind, _ := p["kind"].(string)
	for _, k := range need[kind] {
		if _, ok := p[k]; !ok {
			return apperr.Invalid("params."+k, "A rule of this kind needs this value.")
		}
	}
	// A value of another kind's condition is a mistake, not something to ignore silently.
	for other, keys := range need {
		if other == kind {
			continue
		}
		for _, k := range keys {
			if _, ok := p[k]; ok {
				return apperr.Invalid("params."+k, "This value belongs to a rule of another kind.")
			}
		}
	}
	return nil
}

func appLockerActions() []winmod.Action {
	pCollection := winmod.Param{Name: "collection", Type: winmod.Enum, Required: true, Values: alCollections}
	pBase := winmod.Param{Name: "baseSha256", Type: winmod.Text, Required: true, Min: 64, Max: 64, Pattern: sha256Hex}
	pRuleID := winmod.Param{Name: "ruleId", Type: winmod.GUID}

	list := read("applocker_list", "Read the AppLocker policy of a GPO", 300, pID)
	list.Decode, list.CountField, list.Freshness = winmod.Typed[AppLockerList](), "rules", time.Minute

	set := write("applocker_rule_set", "Add or change an AppLocker rule", 300, rbac.PermGPOManage, change(pID, pCollection, pBase, pRuleID,
		winmod.Param{Name: "name", Type: winmod.Text, Required: true, Min: 1, Max: 128},
		winmod.Param{Name: "description", Type: winmod.Text, Max: 256, AllowEmpty: true},
		winmod.Param{Name: "sid", Type: winmod.SID, Required: true},
		winmod.Param{Name: "action", Type: winmod.Enum, Required: true, Values: []string{"Allow", "Deny"}},
		winmod.Param{Name: "kind", Type: winmod.Enum, Required: true, Values: []string{"path", "publisher", "hash"}},
		winmod.Param{Name: "path", Type: winmod.Text, Min: 1, Max: 260, Pattern: alPathRe},
		winmod.Param{Name: "publisherName", Type: winmod.Text, Min: 1, Max: 512, Pattern: alPublisherRe},
		winmod.Param{Name: "productName", Type: winmod.Text, Min: 1, Max: 256, Pattern: alProductRe},
		winmod.Param{Name: "binaryName", Type: winmod.Text, Min: 1, Max: 256, Pattern: alProductRe},
		winmod.Param{Name: "lowVersion", Type: winmod.Text, Min: 1, Max: 24, Pattern: alVersionRe},
		winmod.Param{Name: "highVersion", Type: winmod.Text, Min: 1, Max: 24, Pattern: alVersionRe},
		winmod.Param{Name: "hashData", Type: winmod.Text, Min: 66, Max: 66, Pattern: alHashRe},
		winmod.Param{Name: "sourceFileName", Type: winmod.Text, Min: 1, Max: 255, Pattern: alFileRe},
		winmod.Param{Name: "sourceFileLength", Type: winmod.Int, Min: 0, Max: 2147483647}))
	set.Check = guardAppLockerRule

	remove := write("applocker_rule_remove", "Remove an AppLocker rule", 300, rbac.PermGPOManage, change(pID, pCollection, pBase,
		winmod.Param{Name: "ruleId", Type: winmod.GUID, Required: true}))

	mode := write("applocker_mode_set", "Set the enforcement mode of an AppLocker rule collection", 300, rbac.PermGPOManage, change(pID, pCollection, pBase,
		winmod.Param{Name: "mode", Type: winmod.Enum, Required: true, Values: []string{"NotConfigured", "AuditOnly", "Enabled"}}))

	defaults := write("applocker_defaults", "Add the default AppLocker rules to a collection", 300, rbac.PermGPOManage, change(pID, pCollection, pBase))

	return []winmod.Action{list, set, remove, mode, defaults}
}
