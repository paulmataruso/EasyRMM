// Package domainmember is the catalog of what is done on a Windows computer
// that is a member of an Active Directory domain: testing and repairing its
// trust with the domain (ADR-0129). The scripts refuse a domain controller.
package domainmember

import (
	"embed"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/adaccount"
)

//go:embed scripts/*.ps1
var scripts embed.FS

func script(name string) string {
	b, err := scripts.ReadFile("scripts/" + name + ".ps1")
	if err != nil {
		panic("domainmember: no script " + name)
	}
	return string(b)
}

// Trust is domain_member.trust_test's result.
type Trust struct {
	Domain string `json:"domain"`
	OK     bool   `json:"ok"`
}

// Repaired is domain_member.trust_repair's result.
type Repaired struct {
	Domain string `json:"domain"`
	// WasOK says the trust was already working before the repair.
	WasOK bool `json:"wasOk"`
	OK    bool `json:"ok"`
}

// Actions returns the catalog entries.
func Actions() []winmod.Action {
	test := winmod.Action{
		Module: modules.DomainMember, Name: "domain_member.trust_test", Label: "Test the trust with the domain", Version: 1,
		Script: script("trust_test"), ScriptSHA256: pins["trust_test"],
		Permission: rbac.PermADView, Timeout: 120, Keep: time.Hour, Decode: winmod.Typed[Trust](),
	}
	// The computer's name is typed to confirm, and the account makes it a
	// step-up (ADR-0055). adaccount.Source.Wrap gives it the account
	// (ADR-0125); no request can name one.
	repair := winmod.Action{
		Module: modules.DomainMember, Name: adaccount.ActionTrustRepair, Label: "Repair the trust with the domain", Version: 1,
		Script: script("trust_repair"), ScriptSHA256: pins["trust_repair"],
		Permission: rbac.PermADManage, Timeout: 300, Changes: true, Keep: 7 * 24 * time.Hour, Decode: winmod.Typed[Repaired](),
		Credential: true, Confirm: true, Subject: "computer", SubjectIsDeviceName: true,
		Params: []winmod.Param{{Name: "computer", Type: winmod.Name, Required: true, Max: 64}},
	}
	return []winmod.Action{test, repair}
}
