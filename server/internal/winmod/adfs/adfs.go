// Package adfs is the catalog of ADR-0137's Active Directory Federation
// Services module: reading a federation server's farm, certificates, trusts
// and recent errors. Every action only reads.
package adfs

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
		panic("adfs: no script " + name)
	}
	return string(b)
}

// Node is one server of the farm.
type Node struct {
	Name          string  `json:"name"`
	Primary       bool    `json:"primary"`
	BehaviorLevel int     `json:"behaviorLevel"`
	Heartbeat     *string `json:"heartbeat"`
}

// Certificate is one certificate the federation server uses.
type Certificate struct {
	// Use is ssl, service_communications, token_signing or token_decrypting.
	Use        string  `json:"use"`
	Primary    bool    `json:"primary"`
	Thumbprint string  `json:"thumbprint"`
	Subject    string  `json:"subject"`
	Expires    *string `json:"expires"`
	// NewCertificateOn and SwitchOn are when automatic rollover will make a
	// new token certificate and start using it; only on a primary one.
	NewCertificateOn *string `json:"newCertificateOn"`
	SwitchOn         *string `json:"switchOn"`
}

// Status is adfs.status's result. What a secondary server or a stopped
// service cannot answer stays empty, and Notes says why.
type Status struct {
	ServiceState   string        `json:"serviceState"`
	Account        string        `json:"account"`
	AccountKind    string        `json:"accountKind"`
	ServiceName    string        `json:"serviceName"`
	DisplayName    string        `json:"displayName"`
	Identifier     string        `json:"identifier"`
	FarmRole       string        `json:"farmRole"`
	PrimaryServer  string        `json:"primaryServer"`
	Database       string        `json:"database"`
	SQLServer      string        `json:"sqlServer"`
	BehaviorLevel  *int          `json:"behaviorLevel"`
	Nodes          []Node        `json:"nodes"`
	AutoRollover   *bool         `json:"autoRollover"`
	GenerationDays *int          `json:"generationDays"`
	PromotionDays  *int          `json:"promotionDays"`
	Certificates   []Certificate `json:"certificates"`
	Notes          []string      `json:"notes"`
}

// RelyingParty is an application or partner that trusts this server's
// sign-ins.
type RelyingParty struct {
	Name        string   `json:"name"`
	Enabled     bool     `json:"enabled"`
	Identifiers []string `json:"identifiers"`
	Monitoring  bool     `json:"monitoring"`
	AutoUpdate  bool     `json:"autoUpdate"`
	MetadataURL string   `json:"metadataUrl"`
	// LastChecked is null when AD FS has never read the partner's metadata,
	// and then CheckSucceeded is null too.
	LastChecked    *string `json:"lastChecked"`
	CheckSucceeded *bool   `json:"checkSucceeded"`
	// Conflict: the partner's published settings differ from what is set here.
	Conflict          bool    `json:"conflict"`
	EncryptionExpires *string `json:"encryptionExpires"`
	SigningExpires    *string `json:"signingExpires"`
}

// ClaimsProvider is a source of sign-ins this server trusts.
type ClaimsProvider struct {
	Name    string `json:"name"`
	Enabled bool   `json:"enabled"`
}

// Trusts is adfs.trusts's result.
type Trusts struct {
	RelyingParties  []RelyingParty   `json:"relyingParties"`
	ClaimsProviders []ClaimsProvider `json:"claimsProviders"`
	Truncated       bool             `json:"truncated"`
}

// Event is a warning or error of the "AD FS/Admin" log.
type Event struct {
	Time    string `json:"time"`
	ID      int    `json:"id"`
	Level   string `json:"level"`
	Message string `json:"message"`
}

// Events is adfs.events's result, newest first.
type Events struct {
	Events []Event `json:"events"`
}

func read[T any](name, label string, timeout int) winmod.Action {
	return winmod.Action{
		Module: modules.ADFS, Name: "adfs." + name, Label: label, Version: 1,
		Script: script(name), ScriptSHA256: pins[name], Permission: rbac.PermADFSView,
		Timeout: timeout, Keep: time.Hour, Freshness: winmod.ReadFreshness, Decode: winmod.Typed[T](),
	}
}

// Actions are the AD FS actions the server can run.
func Actions() []winmod.Action {
	return []winmod.Action{
		read[Status]("status", "Read the AD FS farm and its certificates", 90),
		read[Trusts]("trusts", "List the AD FS trusts", 90),
		read[Events]("events", "Read recent AD FS warnings and errors", 60),
	}
}
