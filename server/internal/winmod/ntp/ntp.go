// Package ntp is the catalog of the NTP/timezone configuration module:
// reading the time service and timezone state, changing the timezone, setting
// the NTP server, and forcing a time resync.
package ntp

import (
	"embed"
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// ServerList is what a source list may be: host names or IPv4 addresses, each with an optional flags suffix
// (",0x8"), separated by single spaces. The list goes into the registry value the time service reads.
var ServerList = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9.-]*(,0x[0-9A-Fa-f]{1,2})?( [A-Za-z0-9][A-Za-z0-9.-]*(,0x[0-9A-Fa-f]{1,2})?)*$`)

//go:embed scripts/*.ps1
var scripts embed.FS

func script(name string) string {
	b, err := scripts.ReadFile("scripts/" + name + ".ps1")
	if err != nil {
		panic("ntp: no script " + name)
	}
	return string(b)
}

// Status is ntp.status's result.
type Status struct {
	Timezone  Timezone    `json:"timezone"`
	Service   ServiceInfo `json:"service"`
	Config    NTPConfig   `json:"config"`
	Peers     []Peer      `json:"peers"`
	Domain    Domain      `json:"domain"`
	SystemUTC string      `json:"systemTimeUtc"`
}

// Domain says where the computer stands in a domain, which decides whether it may have a manual time source: a member
// takes its time from the domain (NT5DS) and only the PDC emulator is meant to use an outside source.
type Domain struct {
	Joined bool `json:"joined"`
	// Role is Win32_ComputerSystem.DomainRole: 0-1 standalone, 2-3 member, 4-5 domain controller.
	Role  int  `json:"role"`
	IsPDC bool `json:"isPdc"`
}

// Guarded says a manual source needs the operator's confirmation on this computer.
func (d Domain) Guarded() bool { return d.Joined && !d.IsPDC }

// Timezone describes the system's timezone.
type Timezone struct {
	ID           string `json:"id"`
	DisplayName  string `json:"displayName"`
	StandardName string `json:"standardName"`
	UTCOffset    string `json:"utcOffset"`
	DaylightName string `json:"daylightName"`
	SupportsDST  bool   `json:"supportsDst"`
	IsDST        bool   `json:"isDst"`
}

// ServiceInfo describes the Windows Time service.
type ServiceInfo struct {
	State         string  `json:"state"`
	Source        string  `json:"source"`
	LastSync      *string `json:"lastSync"`
	LastSyncError *string `json:"lastSyncError"`
	// OffsetMs is the last measured offset from the source in milliseconds, negative when the clock is behind; nil when
	// the service reports none (stopped, or never synchronized).
	OffsetMs *float64 `json:"offsetMs"`
	Stratum  *int     `json:"stratum"`
}

// NTPConfig holds the registry-level NTP configuration.
type NTPConfig struct {
	NTPServer string `json:"ntpServer"`
	Type      string `json:"type"`
}

// Peer is one NTP peer.
type Peer struct {
	Name         string  `json:"name"`
	State        string  `json:"state"`
	LastSync     *string `json:"lastSync"`
	PollInterval int     `json:"pollInterval"`
}

// Changed is what a configuration change returns.
type Changed struct {
	Summary string `json:"summary"`
}

// SyncResult is what force_sync returns.
type SyncResult struct {
	Summary  string  `json:"summary"`
	Output   string  `json:"output"`
	Source   string  `json:"source"`
	LastSync *string `json:"lastSync"`
}

// Actions returns the NTP module's catalog entries.
func Actions() []winmod.Action {
	status := winmod.Action{
		Module: modules.NTP,
		Name:   "ntp.status", Label: "Read the time service and timezone", Version: 1,
		Script: script("status"), ScriptSHA256: pins["status"],
		Permission: rbac.PermDeviceView, Timeout: 60,
		Keep: time.Hour, Decode: winmod.Typed[Status](),
	}
	status.Freshness = 5 * time.Minute
	status.Schedule = time.Hour

	setTZ := winmod.Action{
		Module: modules.NTP,
		Name:   "ntp.set_timezone", Label: "Set the timezone", Version: 1,
		Script: script("set_timezone"), ScriptSHA256: pins["set_timezone"],
		Permission: rbac.PermDeviceConfigure, Timeout: 30, Changes: true,
		Keep: 7 * 24 * time.Hour, Decode: winmod.Typed[Changed](),
		Params: []winmod.Param{
			{Name: "timezoneId", Type: winmod.Text, Required: true, Min: 1, Max: 128},
		},
	}

	setNTP := winmod.Action{
		Module: modules.NTP,
		Name:   "ntp.set_ntp_server", Label: "Set the NTP server", Version: 1,
		Script: script("set_ntp_server"), ScriptSHA256: pins["set_ntp_server"],
		Permission: rbac.PermDeviceConfigure, Timeout: 30, Changes: true,
		Keep: 7 * 24 * time.Hour, Decode: winmod.Typed[Changed](),
		Params: []winmod.Param{
			{Name: "server", Type: winmod.Text, Required: true, Min: 1, Max: 253, Pattern: ServerList},
			{Name: "syncType", Type: winmod.Enum, Values: []string{"NTP", "NT5DS", "AllSync"}},
			// The operator confirmed a manual source on a domain member or domain controller (the script refuses without it).
			{Name: "confirmDomain", Type: winmod.Bool},
		},
	}

	forceSync := winmod.Action{
		Module: modules.NTP,
		Name:   "ntp.force_sync", Label: "Force a time resync", Version: 1,
		Script: script("force_sync"), ScriptSHA256: pins["force_sync"],
		Permission: rbac.PermDeviceConfigure, Timeout: 30, Changes: true,
		Keep: 7 * 24 * time.Hour, Decode: winmod.Typed[SyncResult](),
	}

	return []winmod.Action{status, setTZ, setNTP, forceSync}
}
