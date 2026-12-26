// Package adlds is the catalog of ADR-0139's AD LDS module: reading the instances of Active Directory Lightweight
// Directory Services on a computer that has the role. It reads only. The scripts are built from src/ by gen.sh.
package adlds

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
		panic("adlds: no script " + name)
	}
	return string(b)
}

// Certificate is what an instance's SSL port presents. State is "present", "none" (the port answers but cannot finish
// a TLS handshake), "unknown" (the port does not answer) or "skipped" (the instance is not running).
type Certificate struct {
	State   string  `json:"state"`
	Subject string  `json:"subject"`
	Expires *string `json:"expires"`
}

// Instance is one AD LDS instance. DirectoryRead is "ok", "failed" or "skipped" (not running). ReplicaRead is the same
// with "unreadable" for an instance that gives the agent's account no rights to its configuration partition.
type Instance struct {
	Name           string      `json:"name"`
	ServiceState   string      `json:"serviceState"`
	ServiceAccount string      `json:"serviceAccount"`
	LDAPPort       int         `json:"ldapPort"`
	SSLPort        int         `json:"sslPort"`
	DataPath       string      `json:"dataPath"`
	DataBytes      *int64      `json:"dataBytes"`
	LogPath        string      `json:"logPath"`
	LogBytes       *int64      `json:"logBytes"`
	DirectoryRead  string      `json:"directoryRead"`
	Partitions     []string    `json:"partitions"`
	ReplicaRead    string      `json:"replicaRead"`
	Replicas       []string    `json:"replicas"`
	Certificate    Certificate `json:"certificate"`
}

// Instances is adlds.instance_list's result.
type Instances struct {
	Instances []Instance `json:"instances"`
	Truncated bool       `json:"truncated"`
}

// Actions are the AD LDS actions the server can run: one read (ADR-0139).
func Actions() []winmod.Action {
	return []winmod.Action{{
		Module: modules.ADLDS, Name: "adlds.instance_list", Label: "Read the AD LDS instances", Version: 1,
		Script: script("instance_list"), ScriptSHA256: pins["instance_list"], Permission: rbac.PermADLDSView,
		Timeout: 120, Keep: time.Hour, Freshness: 5 * time.Minute, Decode: winmod.Typed[Instances](),
		CountField: "instances",
	}}
}
