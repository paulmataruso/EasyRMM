// Package winrm is the catalog of the WinRM management module: reading WinRM
// configuration, enabling WinRM for remote management, and disabling it.
package winrm

import (
	"embed"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

//go:embed scripts/*.ps1
var scripts embed.FS

func script(name string) string {
	b, err := scripts.ReadFile("scripts/" + name + ".ps1")
	if err != nil {
		panic("winrm: no script " + name)
	}
	return string(b)
}

// Status is winrm.status's result.
type Status struct {
	Service   ServiceInfo     `json:"service"`
	Listeners []Listener      `json:"listeners"`
	Auth      map[string]bool `json:"auth"`
	Config    map[string]any  `json:"config"`
	Firewall  []FirewallRule  `json:"firewall"`
}

// ServiceInfo describes the WinRM service.
type ServiceInfo struct {
	State     string `json:"state"`
	StartType string `json:"startType"`
}

// Listener describes one WinRM listener.
type Listener struct {
	Address        string `json:"address"`
	Transport      string `json:"transport"`
	Port           int    `json:"port"`
	Hostname       string `json:"hostname"`
	Enabled        bool   `json:"enabled"`
	CertThumbprint string `json:"certThumbprint"`
}

// FirewallRule describes a WinRM firewall rule.
type FirewallRule struct {
	Name      string `json:"name"`
	Enabled   bool   `json:"enabled"`
	Direction string `json:"direction"`
	Action    string `json:"action"`
	Port      string `json:"port"`
	Profile   string `json:"profile"`
}

// EnableResult is winrm.enable's result.
type EnableResult struct {
	Summary   string   `json:"summary"`
	Transport string   `json:"transport"`
	Port      int      `json:"port"`
	Steps     []string `json:"steps"`
}

// DisableResult is winrm.disable's result.
type DisableResult struct {
	Summary string   `json:"summary"`
	Steps   []string `json:"steps"`
}

// Actions returns the WinRM module's catalog entries.
func Actions() []winmod.Action {
	status := winmod.Action{
		Module: modules.WinRM,
		Name:   "winrm.status", Label: "Read WinRM configuration", Version: 1,
		Script: script("status"), ScriptSHA256: pins["status"],
		Permission: rbac.PermDeviceView, Timeout: 60,
		Keep: time.Hour, Decode: winmod.Typed[Status](),
	}
	status.Freshness = 5 * time.Minute
	status.Schedule = time.Hour

	enable := winmod.Action{
		Module: modules.WinRM,
		Name:   "winrm.enable", Label: "Enable WinRM", Version: 1,
		Script: script("enable"), ScriptSHA256: pins["enable"],
		Permission: rbac.PermDeviceConfigure, Timeout: 120, Changes: true, Confirm: true,
		Subject: "transport",
		Keep:    7 * 24 * time.Hour, Decode: winmod.Typed[EnableResult](),
		Params: []winmod.Param{
			{Name: "transport", Type: winmod.Enum, Required: true, Values: []string{"HTTP", "HTTPS"}},
		},
	}

	disable := winmod.Action{
		Module: modules.WinRM,
		Name:   "winrm.disable", Label: "Disable WinRM", Version: 1,
		Script: script("disable"), ScriptSHA256: pins["disable"],
		Permission: rbac.PermDeviceConfigure, Timeout: 60, Changes: true, Confirm: true,
		Subject: "deviceName", SubjectIsDeviceName: true,
		Keep: 7 * 24 * time.Hour, Decode: winmod.Typed[DisableResult](),
		Params: []winmod.Param{
			{Name: "deviceName", Type: winmod.Name, Required: true, Max: 64},
		},
	}

	return []winmod.Action{status, enable, disable}
}
