// Package trust is the host trust and migration settings work package of ADR-0115 (sections 2.3 and 2.4). Trust adds another
// Hyper-V host's computer account to a host's Hyper-V Administrators group for some hours; the host's own task takes it out
// again. Migration settings are Hyper-V's own, set for Kerberos, with the two firewall rules a move needs.
package trust

import (
	"embed"
	"encoding/json"
	"net/netip"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// The names of the actions the server's gate acts on.
const (
	ActionStatus = "hyperv.host_trust_status"
	ActionGrant  = "hyperv.host_trust_grant"
	ActionRevoke = "hyperv.host_trust_revoke"
)

// Actions are the package's four actions.
//
// The grant is tier 3 (the computer's name typed, and a step-up) and the revoke tier 2; both need hyperv.trust, which only
// organization administrators hold. Both are Gated: the server checks the other host and adds what it last reported of
// itself. The status is read hourly, so that a trust that ended is recorded without anyone opening the tab.
func Actions() []winmod.Action {
	status := hvlib.Read(src, "host_trust_status", "Read the host's trust and migration readiness", 120, rbac.PermHyperVView)
	status.Decode, status.Freshness, status.Schedule = winmod.Typed[Status](), time.Minute, time.Hour

	grant := hvlib.DeviceSubject(hvlib.Tier3(src, "host_trust_grant", "Trust a Hyper-V host for a time", 120, rbac.PermHyperVTrust, "device",
		hvlib.Device(),
		winmod.Param{Name: "peerDeviceId", Type: winmod.GUID, Required: true},
		winmod.Param{Name: "grantId", Type: winmod.GUID, Required: true},
		winmod.Param{Name: "hours", Type: winmod.Int, Min: 1, Max: 24}))
	grant.Decode, grant.Wait, grant.Gated, grant.Invalidates = winmod.Typed[Granted](), hvlib.WaitTier3, true, []string{ActionStatus}
	grant.AuditFromResult = []string{"grantId", "peerName", "peerSid", "expiresAt", "added", "extended"}

	revoke := hvlib.DeviceSubject(hvlib.Tier2(src, "host_trust_revoke", "End the trust in a Hyper-V host", 120, rbac.PermHyperVTrust, "device",
		hvlib.Device(),
		winmod.Param{Name: "peerDeviceId", Type: winmod.GUID, Required: true},
		winmod.Param{Name: "grantId", Type: winmod.GUID, Required: true}))
	revoke.Decode, revoke.Wait, revoke.Gated, revoke.Invalidates = winmod.Typed[Revoked](), hvlib.WaitChange, true, []string{ActionStatus}
	revoke.AuditFromResult = []string{"grantId", "peerName", "peerSid", "removed"}

	configure := hvlib.DeviceSubject(hvlib.Tier2(src, "migration_configure", "Change the host's live migration settings", 180, rbac.PermHyperVManage, "device",
		hvlib.Device(),
		winmod.Param{Name: "enabled", Type: winmod.Bool, Required: true},
		winmod.Param{Name: "performance", Type: winmod.Enum, Values: []string{"tcpip", "compression", "smb"}},
		winmod.Param{Name: "maxMigrations", Type: winmod.Int, Min: 1, Max: 8},
		winmod.Param{Name: "network", Type: winmod.Text, Max: 43, Check: checkNetwork},
		winmod.Param{Name: "requireSmbEncryption", Type: winmod.Bool}))
	configure.Decode, configure.Wait = winmod.Typed[hvlib.Changed](), hvlib.WaitChange
	configure.Invalidates = []string{"hyperv.status", ActionStatus}
	configure.AuditFromResult = []string{"old", "new"}

	return []winmod.Action{status, grant, revoke, configure}
}

// checkNetwork takes one network in CIDR form, written as the network itself (no host bits), as Hyper-V wants it.
func checkNetwork(s string) string {
	p, err := netip.ParsePrefix(s)
	if err != nil || p.Masked() != p {
		return "Write the network as an address and a prefix length, such as 192.168.10.0/24."
	}
	return ""
}

// Member is a member of the Hyper-V Administrators group.
type Member struct {
	SID  string `json:"sid"`
	Name string `json:"name"`
}

// Grant is a trust EasyRMM gave on a host and has not ended.
type Grant struct {
	GrantID      string `json:"grantId"`
	PeerDeviceID string `json:"peerDeviceId"`
	PeerName     string `json:"peerName"`
	PeerSID      string `json:"peerSid"`
	CreatedAt    string `json:"createdAt"`
	ExpiresAt    string `json:"expiresAt"`
	// Added says EasyRMM added the account; one that was a member already stays one when the trust ends.
	Added bool `json:"added"`
	// Deferred says the time is up and an open Hyper-V operation is keeping the trust until it ends.
	Deferred bool `json:"deferred"`
	Overdue  bool `json:"overdue"`
	// Armed says the task that ends the trust is there and on.
	Armed     bool    `json:"armed"`
	LastError *string `json:"lastError"`
}

// Ended is a trust that ended in the last 30 days.
type Ended struct {
	GrantID      string `json:"grantId"`
	PeerDeviceID string `json:"peerDeviceId"`
	PeerName     string `json:"peerName"`
	PeerSID      string `json:"peerSid"`
	EndedAt      string `json:"endedAt"`
	// How is expired or revoked.
	How     string `json:"how"`
	Removed bool   `json:"removed"`
}

// Status is what a host says of its domain, its own computer account, its Hyper-V Administrators and what a move needs of it.
type Status struct {
	DomainMember     bool   `json:"domainMember"`
	DomainController bool   `json:"domainController"`
	Domain           string `json:"domain"`
	ComputerName     string `json:"computerName"`
	// ComputerSID is this computer's account as Active Directory names it; empty when the directory could not be asked.
	ComputerSID string   `json:"computerSid"`
	Members     []Member `json:"members"`
	Grants      []Grant  `json:"grants"`
	Ended       []Ended  `json:"ended"`
	// SMBInbound and ListenerRule are the two firewall rules a move needs; null when the computer does not have the rule.
	SMBInbound    *bool `json:"smbInbound"`
	ListenerRule  *bool `json:"listenerRule"`
	SMBEncryption *bool `json:"smbEncryption"`
}

// Granted is the result of a grant.
type Granted struct {
	Done      bool   `json:"done"`
	GrantID   string `json:"grantId"`
	PeerName  string `json:"peerName"`
	PeerSID   string `json:"peerSid"`
	ExpiresAt string `json:"expiresAt"`
	Added     bool   `json:"added"`
	Extended  bool   `json:"extended"`
}

// Revoked is the result of a revoke.
type Revoked struct {
	Done     bool   `json:"done"`
	GrantID  string `json:"grantId"`
	PeerName string `json:"peerName"`
	PeerSID  string `json:"peerSid"`
	Removed  bool   `json:"removed"`
}

// Peer is what the server adds to a grant's parameters: the other host as it last reported itself.
type Peer struct {
	Name   string `json:"name"`
	SID    string `json:"sid"`
	Domain string `json:"domain"`
}

// PeerFromStatus reads a host's stored trust status as a peer. It is false when the host could not name its own account.
func PeerFromStatus(data json.RawMessage) (Peer, bool) {
	var s Status
	if json.Unmarshal(data, &s) != nil || !s.DomainMember || s.ComputerSID == "" || s.ComputerName == "" {
		return Peer{}, false
	}
	return Peer{Name: s.ComputerName, SID: s.ComputerSID, Domain: s.Domain}, true
}
