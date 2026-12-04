package grouppolicy

import (
	"sort"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// DCComplianceGPO is the GPO EasyRMM's compliance fixes write for the domain controllers (ADR-0078, amended 2026-12-04). It is
// created when it is missing and linked to the Domain Controllers OU; the Default Domain Policy and the Default Domain Controllers
// Policy are never edited.
const DCComplianceGPO = "EasyRMM Compliance - Domain Controllers"

// DCRegistrySettings are the registry-based domain controller settings of the compliance library that the fix writes into that
// GPO with Set-GPRegistryValue, with what is written (the script holds the same table and refuses any other setting). Security
// template settings (user rights, security options, audit policy) are not written here: the fix queue marks them "fix in Group Policy Management".
var DCRegistrySettings = map[string]DCRegistryWrite{
	"dc-kerberos-types":       {`HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\Kerberos\Parameters`, "SupportedEncryptionTypes", 24},
	"dc-kdc-default-types":    {`HKLM\SYSTEM\CurrentControlSet\Services\KDC`, "DefaultDomainSupportedEncTypes", 24},
	"dc-ldap-signing":         {`HKLM\SYSTEM\CurrentControlSet\Services\NTDS\Parameters`, "LDAPServerIntegrity", 2},
	"dc-ldap-channel-binding": {`HKLM\SYSTEM\CurrentControlSet\Services\NTDS\Parameters`, "LdapEnforceChannelBinding", 2},
}

// DCRegistryWrite is one DWord a fix writes.
type DCRegistryWrite struct {
	Key, Name string
	Value     int
}

// DCActionName is the action that writes one of DCRegistrySettings.
const DCActionName = "group_policy.dc_compliance_apply"

func dcComplianceActions() []winmod.Action {
	values := make([]string, 0, len(DCRegistrySettings))
	for k := range DCRegistrySettings {
		values = append(values, k)
	}
	sort.Strings(values)
	return []winmod.Action{write("dc_compliance_apply", "Write a compliance setting into EasyRMM's domain controller GPO", 300, rbac.PermGPOManage,
		change(winmod.Param{Name: "setting", Type: winmod.Enum, Required: true, Values: values}))}
}
