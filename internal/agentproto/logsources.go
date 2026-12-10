package agentproto

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"sort"
)

// LogSourcesKey is the agent setting that tunes what the collector keeps
// (ADR-0060, "What is collected"): sources on or off, codes included or
// excluded, a lowest level, priority sources, and up to ten sources of the
// organization's own. The server checks a value with ParseLogSources when it
// is set, and the agent with the same function when it arrives.
const LogsSourcesKey = "logs.sources"

// Limits of the value.
const (
	MaxCustomLogSources = 10
	MaxLogSourceCodes   = 200
	MaxLogSourceFields  = 20
	MaxLogSources       = 40
)

// LogSourceTuning changes one source's default filter. A nil Enabled leaves
// the source as it is.
type LogSourceTuning struct {
	Enabled *bool `json:"enabled,omitempty"`
	// Include adds event codes to what is kept; Exclude drops codes even
	// where the default keeps them.
	Include []string `json:"include,omitempty"`
	Exclude []string `json:"exclude,omitempty"`
	// MinLevel keeps events of this level or worse: info, warn or error.
	MinLevel string `json:"minLevel,omitempty"`
	// Priority marks a source whose blocks are sent first and spooled last
	// dropped.
	Priority *bool `json:"priority,omitempty"`
}

// CustomLogSource is a source of the organization's own: a Windows channel,
// or journal entries by unit or identifier.
type CustomLogSource struct {
	// Name is the source's name in the store: custom. and a short name.
	Name string `json:"name"`
	// Channel is a Windows event channel; Unit and Identifier match the
	// journal on Linux. A source has a channel, or a unit or identifier.
	Channel    string `json:"channel,omitempty"`
	Unit       string `json:"unit,omitempty"`
	Identifier string `json:"identifier,omitempty"`
	LogSourceTuning
	// SensitiveFields are field names whose values need log.view_sensitive,
	// beyond the names every source treats so (a custom source can mark more
	// fields, never fewer).
	SensitiveFields []string `json:"sensitiveFields,omitempty"`
}

// LogSources is the value of LogsSourcesKey.
type LogSources struct {
	// Sources tunes the built-in sources by name.
	Sources map[string]LogSourceTuning `json:"sources,omitempty"`
	Custom  []CustomLogSource          `json:"custom,omitempty"`
}

// BuiltinLogSources are the names of the built-in sources.
var BuiltinLogSources = []string{
	"windows.security", "windows.system", "windows.application", "windows.defender", "windows.powershell",
	"windows.sysmon", "windows.rdp", "windows.wmi", "windows.hyperv",
	"linux.auth", "linux.audit", "linux.system", "linux.av", "linux.file",
}

// AppLogSources are the sources of the applications the collector finds on a
// computer by itself (agent/logcollect's catalog): the ones named ".access"
// and the Docker containers' are off until an organization turns them on,
// the others read from the moment the application is installed. They can be
// tuned like the built-in sources.
var AppLogSources = []string{
	"linux.nginx", "linux.nginx.access", "linux.apache", "linux.apache.access", "linux.bind", "linux.dhcpd",
	"linux.docker", "linux.docker.containers", "linux.postgresql", "linux.mysql", "linux.postfix", "linux.dovecot",
	"linux.fail2ban", "linux.samba", "linux.cups",
	"windows.iis", "windows.iis.access", "windows.dns", "windows.directory", "windows.dfsr", "windows.dhcp",
	"windows.dhcp.audit",
}

var (
	customNameRE = regexp.MustCompile(`^custom\.[a-z0-9][a-z0-9_-]{0,40}$`)
	channelRE    = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9 ._+-]{0,100}(/[A-Za-z0-9 ._+-]{1,60}){0,2}$`)
	unitRE       = regexp.MustCompile(`^[A-Za-z0-9:_.@-]{1,100}$`)
	identRE      = regexp.MustCompile(`^[A-Za-z0-9_.+-]{1,100}$`)
	codeRE       = regexp.MustCompile(`^[A-Za-z0-9_.:-]{1,64}$`)
	fieldRE      = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9_.-]{0,63}$`)
)

func checkTuning(name string, t LogSourceTuning) error {
	if len(t.Include) > MaxLogSourceCodes || len(t.Exclude) > MaxLogSourceCodes {
		return fmt.Errorf("%s lists more than %d codes", name, MaxLogSourceCodes)
	}
	for _, c := range append(append([]string{}, t.Include...), t.Exclude...) {
		if !codeRE.MatchString(c) {
			return fmt.Errorf("%s: %q is not an event code", name, c)
		}
	}
	switch t.MinLevel {
	case "", "info", "warn", "error":
	default:
		return fmt.Errorf("%s: the lowest level must be info, warn or error", name)
	}
	return nil
}

// ParseLogSources reads and checks a value, refusing what is unknown or
// outside the limits, and returns it.
func ParseLogSources(raw json.RawMessage) (LogSources, error) {
	var v LogSources
	if len(bytes.TrimSpace(raw)) == 0 {
		return v, errors.New("the value is empty")
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&v); err != nil {
		return LogSources{}, fmt.Errorf("the value is not a log sources document: %w", err)
	}
	if dec.More() {
		return LogSources{}, errors.New("the value has more than one document")
	}
	if len(v.Sources) > MaxLogSources {
		return LogSources{}, fmt.Errorf("more than %d sources are tuned", MaxLogSources)
	}
	names := make([]string, 0, len(v.Sources))
	for n := range v.Sources {
		names = append(names, n)
	}
	sort.Strings(names)
	for _, n := range names {
		known := slices.Contains(BuiltinLogSources, n) || slices.Contains(AppLogSources, n)
		if !known {
			return LogSources{}, fmt.Errorf("%q is not a source: tune a built-in one, or add a custom one", n)
		}
		if err := checkTuning(n, v.Sources[n]); err != nil {
			return LogSources{}, err
		}
	}
	if len(v.Custom) > MaxCustomLogSources {
		return LogSources{}, fmt.Errorf("at most %d custom sources", MaxCustomLogSources)
	}
	seen := map[string]bool{}
	for _, c := range v.Custom {
		if !customNameRE.MatchString(c.Name) || seen[c.Name] {
			return LogSources{}, fmt.Errorf("%q is not a name for a custom source (custom. and letters, digits, - or _), or is used twice", c.Name)
		}
		seen[c.Name] = true
		switch {
		case c.Channel != "" && (c.Unit != "" || c.Identifier != ""):
			return LogSources{}, fmt.Errorf("%s: give a Windows channel, or a unit or identifier, not both", c.Name)
		case c.Channel == "" && c.Unit == "" && c.Identifier == "":
			return LogSources{}, fmt.Errorf("%s needs a Windows channel, or a unit or identifier", c.Name)
		case c.Channel != "" && !channelRE.MatchString(c.Channel):
			return LogSources{}, fmt.Errorf("%s: %q is not a channel name", c.Name, c.Channel)
		case c.Unit != "" && !unitRE.MatchString(c.Unit):
			return LogSources{}, fmt.Errorf("%s: %q is not a unit name", c.Name, c.Unit)
		case c.Identifier != "" && !identRE.MatchString(c.Identifier):
			return LogSources{}, fmt.Errorf("%s: %q is not a syslog identifier", c.Name, c.Identifier)
		}
		if err := checkTuning(c.Name, c.LogSourceTuning); err != nil {
			return LogSources{}, err
		}
		if len(c.SensitiveFields) > MaxLogSourceFields {
			return LogSources{}, fmt.Errorf("%s marks more than %d fields", c.Name, MaxLogSourceFields)
		}
		for _, f := range c.SensitiveFields {
			if !fieldRE.MatchString(f) {
				return LogSources{}, fmt.Errorf("%s: %q is not a field name", c.Name, f)
			}
		}
	}
	return v, nil
}
