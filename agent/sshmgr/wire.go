//go:build linux

package sshmgr

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// The wire between the agent and the server (ADR-0102): what the server's catalog sends in (flat parameters, named as
// the console names them) and what the server's result types (server/internal/winmod/linuxssh/types.go) accept back.
// The actions keep their own working types; Handle runs fromWire on the parameters before an action and toWire on its
// answer. testdata/sshcontract holds the agent's real answers and the console's requests, and the tests of both
// sides read them.

func init() { Register("change_status", changeStatus) }

// fromWire turns the catalog's parameters of an action into the ones its handler decodes.
func fromWire(action string, raw []byte) ([]byte, error) {
	var m map[string]json.RawMessage
	if err := json.Unmarshal(raw, &m); err != nil {
		return nil, Fail("bad_params", "The action's parameters are not valid.")
	}
	// computer is the typed confirmation, and a restore's keyId names the backup the server read: the server acts on both.
	delete(m, "computer")
	if strings.HasSuffix(action, "_restore") {
		delete(m, "keyId")
	}
	if action == "config_preview" || action == "config_apply" {
		spec := map[string][]string{}
		for name, kw := range catalogSettings {
			v, ok := m[name]
			if !ok {
				continue
			}
			delete(m, name)
			vals, err := settingValues(name, v)
			if err != nil {
				return nil, err
			}
			spec[kw] = vals
		}
		if _, ok := m["settings"]; ok {
			return nil, Fail("bad_params", "The action's parameters are not valid.")
		}
		b, _ := json.Marshal(spec)
		m["settings"] = b
	}
	return json.Marshal(m)
}

// catalogSettings are the catalog's setting parameters and the sshd keyword each sets.
var catalogSettings = map[string]string{
	"ports": "Port", "listenAddress": "ListenAddress", "addressFamily": "AddressFamily", "permitRootLogin": "PermitRootLogin",
	"pubkeyAuthentication": "PubkeyAuthentication", "passwordAuthentication": "PasswordAuthentication",
	"kbdInteractiveAuthentication": "KbdInteractiveAuthentication", "authenticationMethods": "AuthenticationMethods",
	"maxAuthTries": "MaxAuthTries", "loginGraceTime": "LoginGraceTime", "maxSessions": "MaxSessions", "maxStartups": "MaxStartups",
	"clientAliveInterval": "ClientAliveInterval", "clientAliveCountMax": "ClientAliveCountMax", "x11Forwarding": "X11Forwarding",
	"allowAgentForwarding": "AllowAgentForwarding", "allowTcpForwarding": "AllowTcpForwarding", "permitTunnel": "PermitTunnel",
	"gatewayPorts": "GatewayPorts", "allowUsers": "AllowUsers", "denyUsers": "DenyUsers", "allowGroups": "AllowGroups",
	"denyGroups": "DenyGroups", "useDNS": "UseDNS", "printMotd": "PrintMotd", "logLevel": "LogLevel",
}

// settingValues reads one catalog value: a number or a text. "default" and an empty text remove the setting from the
// drop-in (no values); a list is split where sshd's own line would be.
func settingValues(name string, raw json.RawMessage) ([]string, error) {
	var text string
	var n json.Number
	if err := json.Unmarshal(raw, &text); err != nil {
		if err := json.Unmarshal(raw, &n); err != nil {
			return nil, Fail("bad_params", "The action's parameters are not valid.")
		}
		text = n.String()
	}
	text = strings.TrimSpace(text)
	if text == "" || text == "default" {
		return []string{}, nil
	}
	switch name {
	case "ports", "listenAddress":
		return strings.Split(text, ","), nil
	case "authenticationMethods", "allowUsers", "denyUsers", "allowGroups", "denyGroups":
		return strings.Fields(text), nil
	}
	return []string{text}, nil
}

// toWire turns what an action answered into the server's result type for it.
func toWire(e *Env, action string, data any) any {
	switch d := data.(type) {
	case StatusData:
		return wireStatus(e, d)
	case usersAnswer:
		return wireUsers(d)
	case sessionsAnswer:
		return wireSessions(d)
	case *Preview:
		return wirePreview(d)
	case applied:
		return wireApplied(d)
	case map[string]any:
		return wireMap(action, d)
	}
	return data
}

// ---- status ----

type wireSetting struct {
	Name   string `json:"name"`
	Value  string `json:"value"`
	Source string `json:"source,omitempty"`
}

type wireMatch struct {
	Criteria string        `json:"criteria"`
	Source   string        `json:"source,omitempty"`
	Settings []wireSetting `json:"settings"`
}

type wireHostKey struct {
	Path        string `json:"path"`
	KeyType     string `json:"keyType"`
	Bits        int    `json:"bits"`
	Fingerprint string `json:"fingerprint"`
	PublicKey   string `json:"publicKey"`
}

type wireStatusData struct {
	Version         string        `json:"version"`
	Unit            string        `json:"unit"`
	Active          bool          `json:"active"`
	SocketActivated bool          `json:"socketActivated"`
	Ports           []int         `json:"ports"`
	ListenAddresses []string      `json:"listenAddresses"`
	Settings        []wireSetting `json:"settings"`
	Matches         []wireMatch   `json:"matches"`
	HardeningKeys   []string      `json:"hardeningKeys"`
	CryptoPolicy    string        `json:"cryptoPolicy,omitempty"`
	SELinux         string        `json:"selinux,omitempty"`
	HostKeys        []wireHostKey `json:"hostKeys"`
	OpenChange      string        `json:"openChange,omitempty"`
	CanRevert       bool          `json:"canRevert"`
	ConfigError     string        `json:"configError,omitempty"`
}

func wireStatus(e *Env, d StatusData) wireStatusData {
	out := wireStatusData{
		Version: d.Version, Unit: d.Unit.Name, Active: d.Unit.Active, SocketActivated: d.Unit.Socket != "",
		Ports: nonNil(d.Ports), ListenAddresses: []string{}, Settings: []wireSetting{}, Matches: []wireMatch{},
		HardeningKeys: nonNil(d.Hardening), CryptoPolicy: d.CryptoPolicy, HostKeys: []wireHostKey{},
		CanRevert: d.Systemd, ConfigError: d.ConfigError,
	}
	if e.SELinux != nil && e.SELinux() {
		out.SELinux = "enforcing"
	}
	if d.Change != nil {
		out.OpenChange = d.Change.OpID
	}
	for _, s := range d.Settings {
		out.Settings = append(out.Settings, wireSettings(s.Key, s.Values, s.Sources)...)
		if s.Key == "listenaddress" {
			out.ListenAddresses = append(out.ListenAddresses, s.Values...)
		}
	}
	for _, m := range d.Matches {
		out.Matches = append(out.Matches, wireMatch{Criteria: m.Criteria, Source: m.File, Settings: []wireSetting{}})
	}
	for _, h := range d.HostKeys {
		out.HostKeys = append(out.HostKeys, wireHostKey{Path: h.Path, KeyType: shortType(h.Type), Bits: h.Bits, Fingerprint: h.Fingerprint, PublicKey: h.PublicKey})
	}
	return out
}

// wireSettings makes one setting per value, each with the file that sets it (the value's own when the lines and the
// values pair up, the first file otherwise).
func wireSettings(key string, values []string, sources []Source) []wireSetting {
	out := make([]wireSetting, 0, len(values))
	for i, v := range values {
		s := wireSetting{Name: key, Value: v}
		switch {
		case len(sources) == len(values):
			s.Source = sources[i].File
		case len(sources) > 0:
			s.Source = sources[0].File
		}
		out = append(out, s)
	}
	return out
}

func nonNil[T any](l []T) []T {
	if l == nil {
		return []T{}
	}
	return l
}

// shortType is a key's type as the server names it: ed25519, ecdsa, rsa (or the type itself when it is none of them).
func shortType(t string) string {
	switch {
	case strings.Contains(t, "ed25519"):
		return "ed25519"
	case strings.Contains(t, "ecdsa"):
		return "ecdsa"
	case t == "ssh-rsa" || strings.HasPrefix(t, "rsa-sha2"):
		return "rsa"
	}
	return t
}

// ---- users ----

type usersAnswer struct {
	Users             []UserEntry
	Next              int
	KeysFileSupported bool
}

type wireKeyLine struct {
	ID          string   `json:"id"`
	KeyType     string   `json:"keyType,omitempty"`
	Bits        int      `json:"bits,omitempty"`
	Fingerprint string   `json:"fingerprint,omitempty"`
	Comment     string   `json:"comment,omitempty"`
	Options     []string `json:"options,omitempty"`
	Unparsed    bool     `json:"unparsed,omitempty"`
}

type wireKeyPair struct {
	Path        string `json:"path"`
	KeyType     string `json:"keyType"`
	Bits        int    `json:"bits"`
	Fingerprint string `json:"fingerprint"`
	PublicKey   string `json:"publicKey"`
}

type wireUser struct {
	Name              string        `json:"name"`
	UID               int           `json:"uid"`
	Home              string        `json:"home"`
	Shell             string        `json:"shell"`
	Admin             bool          `json:"admin"`
	Locked            bool          `json:"locked"`
	Expired           bool          `json:"expired"`
	SSHAllowed        bool          `json:"sshAllowed"`
	KeysFile          string        `json:"keysFile"`
	KeysFileSupported bool          `json:"keysFileSupported"`
	Problem           string        `json:"problem,omitempty"`
	Keys              []wireKeyLine `json:"keys"`
	KeyPairs          []wireKeyPair `json:"keyPairs"`
}

func wireUsers(d usersAnswer) any {
	users := make([]wireUser, 0, len(d.Users))
	for _, u := range d.Users {
		w := wireUser{
			Name: u.Name, UID: u.UID, Home: u.Home, Shell: u.Shell, Admin: u.Admin, Locked: u.Locked, Expired: u.Expired,
			SSHAllowed: u.SSHAllowed, KeysFile: filepath.Join(u.Home, keysDirName, keysFileName), KeysFileSupported: d.KeysFileSupported,
			Problem: u.Problem, Keys: []wireKeyLine{}, KeyPairs: []wireKeyPair{},
		}
		for _, k := range u.Keys {
			// The options EasyRMM does not write are shown with the others: the line still works for sshd.
			opts := append(append([]string{}, k.Options...), k.Refused...)
			w.Keys = append(w.Keys, wireKeyLine{ID: k.ID, KeyType: shortType(k.Type), Bits: k.Bits, Fingerprint: k.Fingerprint,
				Comment: k.Comment, Options: opts, Unparsed: k.Unparsable})
		}
		for _, p := range u.KeyPairs {
			w.KeyPairs = append(w.KeyPairs, wireKeyPair{Path: p.Path, KeyType: shortType(p.Type), Bits: p.Bits, Fingerprint: p.Fingerprint, PublicKey: p.PublicKey})
		}
		users = append(users, w)
	}
	var next *int
	if d.Next >= 0 {
		next = &d.Next
	}
	return struct {
		Users       []wireUser `json:"users"`
		NextFromUID *int       `json:"nextFromUid"`
	}{users, next}
}

// ---- sessions ----

type sessionsAnswer struct{ Sessions []Session }

func wireSessions(d sessionsAnswer) any {
	type s struct {
		User   string `json:"user"`
		Remote string `json:"remote"`
		Local  string `json:"local"`
		Port   int    `json:"port"`
	}
	out := make([]s, 0, len(d.Sessions))
	for _, x := range d.Sessions {
		out = append(out, s{User: x.User, Remote: x.Peer, Local: x.Local, Port: x.LocalPort})
	}
	return struct {
		Sessions []s `json:"sessions"`
	}{out}
}

// ---- config_preview, config_apply ----

func wirePreview(pv *Preview) any {
	type guard struct {
		Code    string `json:"code"`
		OK      bool   `json:"ok"`
		Message string `json:"message,omitempty"`
	}
	out := struct {
		Diff            string        `json:"diff"`
		Before          []wireSetting `json:"before"`
		After           []wireSetting `json:"after"`
		Guards          []guard       `json:"guards"`
		Allowed         bool          `json:"allowed"`
		SELinuxPort     int           `json:"selinuxPort,omitempty"`
		InstallsPackage string        `json:"installsPackage,omitempty"`
		Warnings        []string      `json:"warnings,omitempty"`
	}{Before: []wireSetting{}, After: []wireSetting{}, Guards: []guard{}, Allowed: !pv.Refused, InstallsPackage: pv.Install}
	var diff strings.Builder
	for _, l := range pv.Diff {
		op := "  "
		switch l.Op {
		case "add", "+":
			op = "+ "
		case "remove", "del", "-":
			op = "- "
		}
		diff.WriteString(op + l.Line + "\n")
	}
	out.Diff = diff.String()
	for _, f := range pv.Effects {
		for _, v := range f.Before {
			out.Before = append(out.Before, wireSetting{Name: f.Key, Value: v})
		}
		for _, v := range f.After {
			s := wireSetting{Name: f.Key, Value: v}
			if f.Source != nil {
				s.Source = f.Source.File
			}
			out.After = append(out.After, s)
		}
	}
	for _, g := range pv.Guards {
		out.Guards = append(out.Guards, guard{Code: g.Code, OK: g.Warn, Message: g.Message})
		if g.Warn {
			out.Warnings = append(out.Warnings, g.Message)
		}
	}
	if pv.plan != nil && len(pv.plan.semaPorts) > 0 {
		out.SELinuxPort = pv.plan.semaPorts[0]
	}
	return out
}

type wireChange struct {
	OpID     string `json:"opId"`
	State    string `json:"state"`
	Reason   string `json:"reason,omitempty"`
	Deadline string `json:"deadline,omitempty"`
	Probed   []int  `json:"probed,omitempty"`
}

func wireApplied(d applied) any {
	ch := wireChange{OpID: d.OpID, State: d.State, Deadline: rfc3339(d.Deadline)}
	for _, p := range d.Probes {
		if p.Banner {
			ch.Probed = append(ch.Probed, p.Port)
		}
	}
	sort.Ints(ch.Probed)
	return struct {
		Change  wireChange `json:"change"`
		Summary string     `json:"summary"`
	}{ch, "The change is armed. Open a new connection to check it, then keep it" + untilText(ch.Deadline) + "; otherwise this computer puts it back."}
}

func untilText(deadline string) string {
	if deadline == "" {
		return ""
	}
	return " before " + deadline
}

// rfc3339 reads the time the revert library writes ("2026-12-12 10:00:00 UTC"); a text that is not one gives "".
func rfc3339(s string) string {
	if t, err := time.Parse("2006-01-02 15:04:05 MST", strings.TrimSpace(s)); err == nil {
		return t.UTC().Format(time.RFC3339)
	}
	if t, err := time.Parse(time.RFC3339, strings.TrimSpace(s)); err == nil {
		return t.UTC().Format(time.RFC3339)
	}
	return ""
}

// ---- the actions that answer with a map ----

func wireMap(action string, m map[string]any) any {
	switch action {
	case "service_restart":
		unit, _ := m["restarted"].(string)
		return map[string]any{"unit": unit, "summary": "sshd was restarted (" + unit + ") and answers with its banner."}
	case "hostkey_regenerate", "hostkey_restore":
		return wireKeyChange(action, m)
	case "authkey_add", "userkey_generate":
		if t, ok := m["type"].(string); ok {
			m["type"] = shortType(t)
		}
	}
	return m
}

// wireKeyChange is the answer of a host key change: Applied for a new key, Restored for one put back.
func wireKeyChange(action string, m map[string]any) any {
	op, _ := m["opId"].(string)
	state, _ := m["state"].(string)
	deadline, _ := m["deadlineUtc"].(string)
	path, _ := m["path"].(string)
	fp, _ := m["fingerprint"].(string)
	ch := wireChange{OpID: op, State: state, Deadline: rfc3339(deadline)}
	if state == "unchanged" {
		// The computer already had this key: nothing was armed, and the change is closed.
		ch.State, ch.Reason = "kept", "unchanged"
	}
	if action == "hostkey_restore" {
		return map[string]any{"path": path, "fingerprint": fp, "change": ch}
	}
	return map[string]any{"change": ch, "sealed": m["sealed"],
		"summary": fmt.Sprintf("A new host key (%s) is in place and the old one is backed up. Keep it once clients can connect%s; otherwise this computer puts it back.", fp, untilText(ch.Deadline))}
}

// changeStatus is change_status's answer: the computer's record of a change, as the server's ChangeRecord.
func changeStatus(_ context.Context, e *Env, raw json.RawMessage) (any, error) {
	p, c, err := ownChange(e, raw)
	if err != nil {
		return nil, err
	}
	state := c.State
	switch state {
	case "armed", "kept", "reverting", "reverted", "already_reverted", "revert_failed":
	default:
		state = "unknown"
	}
	return map[string]any{"opId": p.OpID, "state": state, "deadline": rfc3339(c.Deadline)}, nil
}
