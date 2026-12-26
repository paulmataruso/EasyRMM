// Package nps is the catalog of ADR-0138's Network Policy Server module: it reads a RADIUS server's state, its
// clients, its policies and its last decisions. It has no write action. The computer's configuration holds the RADIUS
// shared secrets, so the result types here name every field there is: a result with any other field is refused.
package nps

import (
	"embed"
	"encoding/json"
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
		panic("nps: no script " + name)
	}
	return string(b)
}

// Status is nps.status's result. A null is something the computer could not say.
type Status struct {
	ServiceState        string `json:"serviceState"`
	DomainJoined        bool   `json:"domainJoined"`
	Registered          *bool  `json:"registered"`
	AuditSuccess        *bool  `json:"auditSuccess"`
	AuditFailure        *bool  `json:"auditFailure"`
	FileLogging         bool   `json:"fileLogging"`
	LogFolder           string `json:"logFolder"`
	LogNewFile          string `json:"logNewFile"`
	DiscardOnLogFailure bool   `json:"discardOnLogFailure"`
	SQLLogging          *bool  `json:"sqlLogging"`
}

// Client is one RADIUS client: a switch, access point or VPN server allowed to ask. Its shared secret is never read.
type Client struct {
	Name                 string `json:"name"`
	Address              string `json:"address"`
	Enabled              bool   `json:"enabled"`
	Vendor               string `json:"vendor"`
	RequireAuthenticator bool   `json:"requireAuthenticator"`
}

// ClientList is nps.clients's result.
type ClientList struct {
	Clients   []Client `json:"clients"`
	Truncated bool     `json:"truncated"`
}

// NetworkPolicy is one network policy. Access is "grant", "deny" or "" where the policy does not say.
type NetworkPolicy struct {
	Name       string   `json:"name"`
	Order      int      `json:"order"`
	Enabled    bool     `json:"enabled"`
	Access     string   `json:"access"`
	Conditions []string `json:"conditions"`
}

// RequestPolicy is one connection request policy. Processing is "windows" (checked here), "forward" (sent to
// ServerGroup), "accept" (accepted without checking) or "".
type RequestPolicy struct {
	Name        string   `json:"name"`
	Order       int      `json:"order"`
	Enabled     bool     `json:"enabled"`
	Processing  string   `json:"processing"`
	ServerGroup string   `json:"serverGroup"`
	Conditions  []string `json:"conditions"`
}

// RemoteServer is one member of a remote RADIUS server group.
type RemoteServer struct {
	Address        string `json:"address"`
	AuthPort       int    `json:"authPort"`
	AccountingPort int    `json:"accountingPort"`
	Priority       int    `json:"priority"`
	Weight         int    `json:"weight"`
}

// ServerGroup is a remote RADIUS server group.
type ServerGroup struct {
	Name    string         `json:"name"`
	Servers []RemoteServer `json:"servers"`
}

// Policies is nps.policies's result, each list in processing order.
type Policies struct {
	NetworkPolicies []NetworkPolicy `json:"networkPolicies"`
	RequestPolicies []RequestPolicy `json:"requestPolicies"`
	ServerGroups    []ServerGroup   `json:"serverGroups"`
	Truncated       bool            `json:"truncated"`
}

// Decision is one access request NPS granted (event 6272) or denied (6273).
type Decision struct {
	Time           string `json:"time"`
	Granted        bool   `json:"granted"`
	User           string `json:"user"`
	Client         string `json:"client"`
	ClientAddress  string `json:"clientAddress"`
	PortType       string `json:"portType"`
	CallingStation string `json:"callingStation"`
	RequestPolicy  string `json:"requestPolicy"`
	Policy         string `json:"policy"`
	AuthType       string `json:"authType"`
	ReasonCode     *int   `json:"reasonCode"`
	Reason         string `json:"reason"`
}

// Events is nps.events's result, newest first. The audit flags say whether the computer records decisions at all.
type Events struct {
	AuditSuccess *bool      `json:"auditSuccess"`
	AuditFailure *bool      `json:"auditFailure"`
	Events       []Decision `json:"events"`
}

// typed is winmod.Typed with a last step that words the data for people.
func typed[T any](word func(*T)) func(json.RawMessage) (json.RawMessage, error) {
	return func(data json.RawMessage) (json.RawMessage, error) {
		var v T
		if err := winmod.DecodeStrict(data, &v); err != nil {
			return nil, err
		}
		word(&v)
		return json.Marshal(v)
	}
}

func wordPolicies(p *Policies) {
	for i := range p.NetworkPolicies {
		wordConditions(p.NetworkPolicies[i].Conditions)
	}
	for i := range p.RequestPolicies {
		wordConditions(p.RequestPolicies[i].Conditions)
	}
}

func wordEvents(e *Events) {
	for i := range e.Events {
		d := &e.Events[i]
		if d.ReasonCode == nil {
			continue
		}
		if text, ok := reasons[*d.ReasonCode]; ok {
			d.Reason = text
		}
	}
}

func read(name, label string, timeout int, decode func(json.RawMessage) (json.RawMessage, error)) winmod.Action {
	return winmod.Action{
		Module: modules.NPS, Name: "nps." + name, Label: label, Version: 1,
		Script: script(name), ScriptSHA256: pins[name], Permission: rbac.PermNPSView,
		Timeout: timeout, Keep: time.Hour, Freshness: 5 * time.Minute, Decode: decode,
	}
}

// Actions are the NPS actions the server can run. All of them read.
func Actions() []winmod.Action {
	return []winmod.Action{
		read("status", "Read the Network Policy Server's state", 60, winmod.Typed[Status]()),
		read("clients", "List the RADIUS clients", 60, winmod.Typed[ClientList]()),
		read("policies", "List the NPS policies", 90, typed(wordPolicies)),
		read("events", "Read the last NPS decisions", 90, typed(wordEvents)),
	}
}
