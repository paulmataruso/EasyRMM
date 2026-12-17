package tamper

import (
	"regexp"
	"strings"
)

// The service access list of a protected service (ADR-0116): SYSTEM full
// control, Administrators read only, protected from inheritance. These are
// plain values so that the rules are tested on every platform.
const (
	// AdminRead is SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS |
	// SERVICE_ENUMERATE_DEPENDENTS | SERVICE_INTERROGATE | READ_CONTROL: no
	// stop, change, pause, start, delete or change of the list.
	AdminRead uint32 = 0x1 | 0x4 | 0x8 | 0x80 | 0x20000
	// LockedSDDL is the protected list (SERVICE_ALL_ACCESS for SYSTEM).
	LockedSDDL = "D:P(A;;0xF01FF;;;SY)(A;;0x2008D;;;BA)"
	// DefaultSDDL is the list a service is created with, which unlocking
	// puts back.
	DefaultSDDL = "D:(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCSWLOCRRC;;;IU)(A;;CCLCSWLOCRRC;;;SU)"

	systemSID = "S-1-5-18"
)

// ExcessRights reports whether an allow entry gives sid more than a locked
// service allows: SYSTEM may have anything, everyone else the read rights.
func ExcessRights(sid string, mask uint32) bool {
	if sid == systemSID {
		return false
	}
	return mask&^AdminRead != 0
}

// IsAgentUninstallKey reports whether an uninstall key (its DisplayName,
// Publisher and WindowsInstaller values) is the agent's MSI.
func IsAgentUninstallKey(displayName, publisher string, windowsInstaller uint32) bool {
	return windowsInstaller == 1 && displayName == "EasyRMM Agent" && publisher == "EasyRMM"
}

var actorData = regexp.MustCompile(`<Data Name='(SubjectUserName|SubjectDomainName)'>([^<]*)</Data>`)

// ParseActor reads DOMAIN\user from a Security event's XML (4674, 4798): the
// account that acted. Empty when the event names none, or only a machine
// account.
func ParseActor(eventXML string) string {
	var user, domain string
	for _, m := range actorData.FindAllStringSubmatch(eventXML, -1) {
		if m[1] == "SubjectUserName" {
			user = m[2]
		} else {
			domain = m[2]
		}
	}
	if user == "" || strings.HasSuffix(user, "$") || strings.EqualFold(user, "SYSTEM") {
		return ""
	}
	if domain == "" {
		return user
	}
	return domain + `\` + user
}
