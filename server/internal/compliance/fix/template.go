package fix

import (
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/secedit"
)

// Security-template settings on a domain controller (ADR-0078, amended 2026-12-04, decided in review). A user right, a security
// option or an account policy lives in a GPO's GptTmpl.inf. EasyRMM does not write that file: the GPO backup and import path
// drops a file the backup does not list, and editing the backup's manifest crashed the Group Policy Management Console on
// the test domain, so no write was found that is safe. The control is marked "fix in Group Policy Management", with the exact
// path of the setting. A registry-based domain controller setting is written with Set-GPRegistryValue instead (dc_compliance_apply).

const gpmcRoot = "Computer Configuration > Policies > Windows Settings > Security Settings > "

// accountPolicyPaths are the account policy settings and security options by the name the security policy gives them.
var accountPolicyPaths = map[string]string{
	"MinimumPasswordLength": "Account Policies > Password Policy > Minimum password length",
	"PasswordComplexity":    "Account Policies > Password Policy > Password must meet complexity requirements",
	"PasswordHistorySize":   "Account Policies > Password Policy > Enforce password history",
	"ClearTextPassword":     "Account Policies > Password Policy > Store passwords using reversible encryption",
	"MaximumPasswordAge":    "Account Policies > Password Policy > Maximum password age",
	"MinimumPasswordAge":    "Account Policies > Password Policy > Minimum password age",
	"LockoutBadCount":       "Account Policies > Account Lockout Policy > Account lockout threshold",
	"LockoutDuration":       "Account Policies > Account Lockout Policy > Account lockout duration",
	"ResetLockoutCount":     "Account Policies > Account Lockout Policy > Reset account lockout counter after",
	"EnableGuestAccount":    "Local Policies > Security Options > Accounts: Guest account status",
	"EnableAdminAccount":    "Local Policies > Security Options > Accounts: Administrator account status",
	"NewAdministratorName":  "Local Policies > Security Options > Accounts: Rename administrator account",
	"NewGuestName":          "Local Policies > Security Options > Accounts: Rename guest account",
}

// templateBlock says, for a setting a domain controller's fix would write into the security policy, where to change it. It is ""
// for a setting the fix queue handles another way.
func templateBlock(setting string) string {
	kind, key, ok := jobs.WindowsSettingStore(setting)
	if !ok {
		return ""
	}
	path := ""
	switch {
	case kind == "secedit":
		path = accountPolicyPaths[key]
	case kind == "custom":
		for _, p := range secedit.Privileges {
			if p.Name == key {
				path = "Local Policies > User Rights Assignment > " + p.Label
			}
		}
	}
	if path == "" {
		return ""
	}
	return "Fix in Group Policy Management. On a domain controller this is set by Group Policy, not by EasyRMM. Edit the GPO that applies to the domain controllers at " + gpmcRoot + path + "."
}
