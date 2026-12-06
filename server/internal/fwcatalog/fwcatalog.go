// Package fwcatalog is the firewall rule library (ADR-0101): one list of
// well-known services that the Add forms, the organization templates and the
// inbound policy wizard all draw from. It holds no state and reaches no
// computer; an entry says which ports a service uses, and for the two services
// whose port is the host's own choice (SSH, Remote Desktop) it names where to
// read the real port.
package fwcatalog

import (
	"fmt"
	"slices"
)

// Platforms an entry can apply to.
const (
	Linux   = "linux"
	Windows = "windows"
)

// Who an entry's rule is for by default.
const (
	ScopeAny        = "any"
	ScopeLocal      = "local"
	ScopeManagement = "management"
)

// Protocols of a library rule.
const (
	TCP    = "tcp"
	UDP    = "udp"
	ICMP   = "icmp"
	ICMPv6 = "icmpv6"
)

// Where an entry's port is read from the computer instead of taken from the
// list: sshd's ports, and the Remote Desktop port.
const (
	ResolveSSH = "ssh_ports"
	ResolveRDP = "rdp_port"
)

// EchoRequest is the ICMP type of a ping.
const EchoRequest = "echo-request"

// Rule is one inbound allow an entry stands for. Port is a port, a range such
// as 3268-3269, or (Windows only) a keyword such as RPCEPMap; ICMP rules have
// no port and name a type instead. A rule that names a platform is for that
// platform only.
type Rule struct {
	Protocol string `json:"protocol"`
	Port     string `json:"port,omitempty"`
	ICMPType string `json:"icmpType,omitempty"`
	Platform string `json:"platform,omitempty"`
}

// Entry is one service in the library. An entry has either Rules or Includes
// (a composite that stands for the rules of the entries it names).
type Entry struct {
	ID          string   `json:"id"`
	Label       string   `json:"label"`
	Description string   `json:"description"`
	Platforms   []string `json:"platforms"`
	Rules       []Rule   `json:"rules"`
	Includes    []string `json:"includes,omitempty"`
	// Scope is who the rule should allow by default.
	Scope string `json:"scope"`
	// Resolve names the read that finds the host's own port; Rules then hold
	// the port to use when the read finds none.
	Resolve string `json:"resolve,omitempty"`
	// Firewalld is the firewalld service and UFW the ufw application profile
	// that stand for the entry, where there is one.
	Firewalld string `json:"firewalld,omitempty"`
	UFW       string `json:"ufw,omitempty"`
	// Warning is shown when the entry is chosen.
	Warning string `json:"warning,omitempty"`
}

func both() []string    { return []string{Linux, Windows} }
func winOnly() []string { return []string{Windows} }

func tcp(ports ...string) []Rule {
	r := make([]Rule, len(ports))
	for i, p := range ports {
		r[i] = Rule{Protocol: TCP, Port: p}
	}
	return r
}

func tcpUDP(port string) []Rule {
	return []Rule{{Protocol: TCP, Port: port}, {Protocol: UDP, Port: port}}
}

func udp(port string) []Rule { return []Rule{{Protocol: UDP, Port: port}} }

var entries = []Entry{
	{ID: "ssh", Label: "SSH", Description: "Secure Shell: remote command line.", Platforms: both(), Rules: tcp("22"),
		Scope: ScopeAny, Resolve: ResolveSSH, Firewalld: "ssh", UFW: "OpenSSH"},
	{ID: "http", Label: "Web (HTTP)", Description: "Unencrypted web server.", Platforms: both(), Rules: tcp("80"),
		Scope: ScopeAny, Firewalld: "http"},
	{ID: "https", Label: "Web (HTTPS)", Description: "Encrypted web server.", Platforms: both(), Rules: tcp("443"),
		Scope: ScopeAny, Firewalld: "https"},
	{ID: "http-alt", Label: "Web (alternate ports)", Description: "Web servers on 8080 and 8443.", Platforms: both(),
		Rules: tcp("8080", "8443"), Scope: ScopeAny},
	{ID: "rdp", Label: "Remote Desktop", Description: "Windows Remote Desktop (also xrdp on Linux).", Platforms: both(),
		Rules: tcpUDP("3389"), Scope: ScopeManagement, Resolve: ResolveRDP, Firewalld: "rdp"},
	{ID: "winrm-http", Label: "WinRM (HTTP)", Description: "Windows remote management.", Platforms: winOnly(),
		Rules: tcp("5985"), Scope: ScopeManagement},
	{ID: "winrm-https", Label: "WinRM (HTTPS)", Description: "Windows remote management, encrypted.", Platforms: winOnly(),
		Rules: tcp("5986"), Scope: ScopeManagement},
	{ID: "dns", Label: "DNS", Description: "Name server.", Platforms: both(), Rules: tcpUDP("53"),
		Scope: ScopeLocal, Firewalld: "dns"},
	{ID: "dhcp-server", Label: "DHCP server", Description: "Address server.", Platforms: both(),
		Rules: udp("67"), Scope: ScopeLocal, Firewalld: "dhcp"},
	{ID: "ntp", Label: "Time server (NTP)", Description: "Answers time requests.", Platforms: both(),
		Rules: udp("123"), Scope: ScopeLocal, Firewalld: "ntp"},
	{ID: "smb", Label: "File sharing (SMB)", Description: "Windows file sharing, Samba.", Platforms: both(),
		Rules: tcp("445"), Scope: ScopeLocal, Firewalld: "samba",
		Warning: "File sharing open to every address is risky. Limit it to your own networks."},
	{ID: "ping", Label: "Ping", Description: "Answers ping (ICMP echo) over IPv4 and IPv6.", Platforms: both(),
		Rules: []Rule{{Protocol: ICMP, ICMPType: EchoRequest}, {Protocol: ICMPv6, ICMPType: EchoRequest}}, Scope: ScopeAny},
	{ID: "ldap", Label: "LDAP", Description: "Directory lookups.", Platforms: winOnly(), Rules: tcpUDP("389"), Scope: ScopeLocal},
	{ID: "ldaps", Label: "LDAPS", Description: "Directory lookups, encrypted.", Platforms: winOnly(), Rules: tcp("636"), Scope: ScopeLocal},
	{ID: "kerberos", Label: "Kerberos", Description: "Domain sign-in and password change.", Platforms: winOnly(),
		Rules: slices.Concat(tcpUDP("88"), tcpUDP("464")), Scope: ScopeLocal},
	{ID: "global-catalog", Label: "Global catalog", Description: "Forest-wide directory lookups.", Platforms: winOnly(),
		Rules: tcp("3268-3269"), Scope: ScopeLocal},
	{ID: "rpc", Label: "RPC", Description: "Remote procedure calls: the endpoint mapper and the dynamic ports.", Platforms: winOnly(),
		Rules: tcp("RPCEPMap", "RPC"), Scope: ScopeLocal},
	{ID: "ca-enroll", Label: "Certificate enrollment (DCOM)", Description: "Clients ask the certificate authority for certificates.",
		Platforms: winOnly(), Rules: tcp("RPCEPMap", "RPC"), Scope: ScopeLocal},
	{ID: "dc", Label: "Domain controller", Description: "Everything a domain controller serves: LDAP, LDAPS, Kerberos, global catalog, RPC, DNS and file sharing.",
		Platforms: winOnly(), Includes: []string{"ldap", "ldaps", "kerberos", "global-catalog", "rpc", "dns", "smb"}, Scope: ScopeLocal},
	{ID: "smtp", Label: "Mail (SMTP)", Description: "Receives mail from other servers.", Platforms: both(), Rules: tcp("25"),
		Scope: ScopeAny, Firewalld: "smtp"},
	{ID: "submission", Label: "Mail (submission)", Description: "Users send mail.", Platforms: both(), Rules: tcp("587"),
		Scope: ScopeAny, Firewalld: "smtp-submission"},
	{ID: "imaps", Label: "Mail (IMAPS)", Description: "Users read mail, encrypted.", Platforms: both(), Rules: tcp("993"),
		Scope: ScopeAny, Firewalld: "imaps"},
	{ID: "pop3s", Label: "Mail (POP3S)", Description: "Users fetch mail, encrypted.", Platforms: both(), Rules: tcp("995"),
		Scope: ScopeAny, Firewalld: "pop3s"},
	{ID: "mssql", Label: "SQL Server", Description: "Microsoft SQL Server.", Platforms: both(), Rules: tcp("1433"),
		Scope: ScopeLocal, Firewalld: "ms-sql"},
	{ID: "mysql", Label: "MySQL", Description: "MySQL and MariaDB.", Platforms: both(), Rules: tcp("3306"),
		Scope: ScopeLocal, Firewalld: "mysql"},
	{ID: "postgresql", Label: "PostgreSQL", Description: "PostgreSQL database.", Platforms: both(), Rules: tcp("5432"),
		Scope: ScopeLocal, Firewalld: "postgresql"},
	{ID: "syslog", Label: "Syslog", Description: "Receives log messages.", Platforms: both(),
		Rules: udp("514"), Scope: ScopeLocal, Firewalld: "syslog"},
}

// List returns the library, in display order. The caller may change the copy.
func List() []Entry {
	out := make([]Entry, len(entries))
	for i, e := range entries {
		e.Platforms = slices.Clone(e.Platforms)
		e.Rules = slices.Clone(e.Rules)
		e.Includes = slices.Clone(e.Includes)
		out[i] = e
	}
	return out
}

// Get returns one entry by its id.
func Get(id string) (Entry, bool) {
	for _, e := range List() {
		if e.ID == id {
			return e, true
		}
	}
	return Entry{}, false
}

// ForPlatform returns the entries that apply to a platform.
func ForPlatform(platform string) []Entry {
	var out []Entry
	for _, e := range List() {
		if slices.Contains(e.Platforms, platform) {
			out = append(out, e)
		}
	}
	return out
}

// Expand returns the rules of an entry for a platform: a composite becomes the
// rules of the entries it names, rules for the other platform are left out, and
// repeats are dropped. ports are the host's own ports for an entry that
// resolves (read from the computer); with none, the list's port stands.
func Expand(id, platform string, ports []string) ([]Rule, error) {
	e, ok := Get(id)
	if !ok {
		return nil, fmt.Errorf("fwcatalog: unknown entry %q", id)
	}
	if !slices.Contains(e.Platforms, platform) {
		return nil, fmt.Errorf("fwcatalog: %q is not for %s", id, platform)
	}
	var out []Rule
	add := func(r Rule) {
		if (r.Platform == "" || r.Platform == platform) && !slices.Contains(out, r) {
			out = append(out, r)
		}
	}
	for _, inc := range e.Includes {
		rs, err := Expand(inc, platform, nil)
		if err != nil {
			return nil, err
		}
		for _, r := range rs {
			add(r)
		}
	}
	for _, r := range e.Rules {
		if e.Resolve == "" || len(ports) == 0 || (r.Protocol != TCP && r.Protocol != UDP) {
			add(r)
			continue
		}
		for _, p := range ports {
			add(Rule{Protocol: r.Protocol, Port: p, Platform: r.Platform})
		}
	}
	return out, nil
}
