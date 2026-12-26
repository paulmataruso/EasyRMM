// Package adrms is the catalog of ADR-0140's AD RMS module: reading whether an Active Directory Rights Management
// Services server is set up, healthy and when its certificate ends. It changes nothing: AD RMS is a legacy role, and
// the module has no write action on purpose.
package adrms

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
		panic("adrms: no script " + name)
	}
	return string(b)
}

// Status is adrms.status's result. On a server where the role is installed and no cluster is set up, only Configured
// (false) is filled in.
type Status struct {
	Configured bool `json:"configured"`
	// URLs are empty where the cluster has none (no extranet address set).
	IntranetLicensingURL     string `json:"intranetLicensingUrl"`
	IntranetCertificationURL string `json:"intranetCertificationUrl"`
	ExtranetLicensingURL     string `json:"extranetLicensingUrl"`
	ExtranetCertificationURL string `json:"extranetCertificationUrl"`
	// ScpRegistered says whether the service connection point is registered in Active Directory; null when unknown.
	ScpRegistered *bool       `json:"scpRegistered"`
	Servers       []string    `json:"servers"`
	Database      Database    `json:"database"`
	Certificate   Certificate `json:"certificate"`
	AppPool       AppPool     `json:"appPool"`
	Services      []Service   `json:"services"`
	Events        []Event     `json:"events"`
	// Notes are the parts that could not be read, in words for the person looking.
	Notes []string `json:"notes"`
}

// Database is where the cluster keeps its configuration. Only the kind and the server name are read, never a
// connection string.
type Database struct {
	// Kind is "wid" (Windows Internal Database), "sql" or "" when unknown.
	Kind   string `json:"kind"`
	Server string `json:"server"`
}

// Certificate is the cluster's server licensor certificate. ExpiresAt is null when it could not be read.
type Certificate struct {
	Name      string  `json:"name"`
	ExpiresAt *string `json:"expiresAt"`
}

// AppPool is the IIS application pool of the cluster; State is "" when there is none.
type AppPool struct {
	Name  string `json:"name"`
	State string `json:"state"`
}

// Service is a Windows service of the role.
type Service struct {
	Name        string `json:"name"`
	DisplayName string `json:"displayName"`
	State       string `json:"state"`
	StartType   string `json:"startType"`
}

// Event is one warning or error of the role in the Application log.
type Event struct {
	Time    string `json:"time"`
	ID      int    `json:"id"`
	Level   string `json:"level"`
	Message string `json:"message"`
}

// Actions is the AD RMS catalog: one read, no writes (ADR-0140).
func Actions() []winmod.Action {
	status := winmod.Action{
		Module: modules.ADRMS, Name: "ad_rms.status", Label: "Read the AD RMS server's state", Version: 1,
		Script: script("status"), ScriptSHA256: pins["status"], Permission: rbac.PermADRMSView,
		Timeout: 120, Keep: time.Hour, Freshness: 5 * time.Minute, Decode: winmod.Typed[Status](),
	}
	return []winmod.Action{status}
}
