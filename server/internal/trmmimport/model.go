package trmmimport

import (
	"bytes"
	"encoding/json"
	"strconv"
	"strings"
	"time"
)

// TRMM's answers as EasyRMM reads them. TRMM promises no stable API (its
// documentation says it is made for its own web interface), so the parser
// is tolerant: extra fields are ignored, a missing field is empty, a field of
// another JSON type than expected is read as well as it can be (a number for
// a string, a numeric string for a number) and otherwise left empty, and one
// unreadable element of a list drops that element only. The shapes are TRMM
// 1.6.1's serializers: core/views.py dashboard_info, clients/serializers.py
// ClientSerializer and SiteSerializer, agents/serializers.py
// AgentTableSerializer and AgentSerializer, and the agent's RunScriptResp.

// flexString reads a JSON string, number or boolean as text; null, an object
// or an array is "".
type flexString string

func (f *flexString) UnmarshalJSON(b []byte) error {
	b = bytes.TrimSpace(b)
	switch {
	case len(b) == 0 || b[0] == 'n' || b[0] == '{' || b[0] == '[':
		*f = ""
	case b[0] == '"':
		// A string that does not decode is "", as tolerance asks.
		var s string
		_ = json.Unmarshal(b, &s)
		*f = flexString(s)
	default:
		*f = flexString(b)
	}
	return nil
}

// flexInt reads a JSON number or a numeric string; anything else is 0.
type flexInt int64

func (f *flexInt) UnmarshalJSON(b []byte) error {
	var s flexString
	_ = s.UnmarshalJSON(b)
	n, err := strconv.ParseInt(strings.TrimSpace(string(s)), 10, 64)
	if err != nil {
		if fl, ferr := strconv.ParseFloat(strings.TrimSpace(string(s)), 64); ferr == nil && fl == float64(int64(fl)) {
			n, err = int64(fl), nil
		}
	}
	if err != nil {
		n = 0
	}
	*f = flexInt(n)
	return nil
}

// flexList reads a JSON array, dropping elements that are not readable; a
// value that is not an array is an empty list.
type flexList[T any] []T

func (l *flexList[T]) UnmarshalJSON(b []byte) error {
	// Not an array: an empty list, as tolerance asks.
	var raw []json.RawMessage
	_ = json.Unmarshal(b, &raw)
	out := make([]T, 0, len(raw))
	for _, r := range raw {
		var v T
		if err := json.Unmarshal(r, &v); err == nil {
			out = append(out, v)
		}
	}
	*l = out
	return nil
}

// decodeList reads a top-level JSON array leniently: the answer must be an
// array, its elements are read as flexList reads them.
func decodeList[T any](b []byte) ([]T, error) {
	var raw []json.RawMessage
	if err := json.Unmarshal(b, &raw); err != nil {
		return nil, err
	}
	var l flexList[T]
	_ = l.UnmarshalJSON(b)
	return l, nil
}

// listOf is a top-level list answer for Client.do.
type listOf[T any] struct{ items []T }

func (l *listOf[T]) UnmarshalJSON(b []byte) error {
	items, err := decodeList[T](b)
	if err != nil {
		return err
	}
	l.items = items
	return nil
}

func parseTime(s flexString) *time.Time {
	v := strings.TrimSpace(string(s))
	if v == "" {
		return nil
	}
	for _, layout := range []string{time.RFC3339Nano, "2006-01-02T15:04:05.999999", "2006-01-02 15:04:05.999999-07:00"} {
		if t, err := time.Parse(layout, v); err == nil {
			t = t.UTC()
			return &t
		}
	}
	return nil
}

// DashInfo is GET /core/dashinfo/: only the version is read.
type DashInfo struct {
	Version flexString `json:"trmm_version"`
}

// TRMMSite is a site of GET /clients/sites/, or nested in a client.
type TRMMSite struct {
	ID         flexInt    `json:"id"`
	Name       flexString `json:"name"`
	ClientID   flexInt    `json:"client"`
	ClientName flexString `json:"client_name"`
	AgentCount flexInt    `json:"agent_count"`
}

// TRMMClient is a client of GET /clients/, with the sites the key sees.
type TRMMClient struct {
	ID         flexInt            `json:"id"`
	Name       flexString         `json:"name"`
	AgentCount flexInt            `json:"agent_count"`
	Sites      flexList[TRMMSite] `json:"sites"`
}

// TRMMAgent is a computer of GET /agents/?site=<id>&detail=true.
type TRMMAgent struct {
	AgentID         flexString `json:"agent_id"`
	Hostname        flexString `json:"hostname"`
	SiteName        flexString `json:"site_name"`
	ClientName      flexString `json:"client_name"`
	MonitoringType  flexString `json:"monitoring_type"`
	Plat            flexString `json:"plat"`
	Goarch          flexString `json:"goarch"`
	OperatingSystem flexString `json:"operating_system"`
	Status          flexString `json:"status"`
	LastSeen        flexString `json:"last_seen"`
	SerialNumber    flexString `json:"serial_number"`
}

// PatchPolicy is the effective_patch_policy of a computer's detail: what TRMM
// does with each class of update (manual, approve, ignore, inherit).
type PatchPolicy struct {
	Critical         flexString `json:"critical"`
	Important        flexString `json:"important"`
	Moderate         flexString `json:"moderate"`
	Low              flexString `json:"low"`
	Other            flexString `json:"other"`
	RunTimeFrequency flexString `json:"run_time_frequency"`
}

// Approves says whether the policy has TRMM install some updates by itself.
func (p *PatchPolicy) Approves() bool {
	if p == nil {
		return false
	}
	for _, v := range []flexString{p.Critical, p.Important, p.Moderate, p.Low, p.Other} {
		if strings.EqualFold(strings.TrimSpace(string(v)), "approve") {
			return true
		}
	}
	return false
}

// TRMMAgentDetail is GET /agents/<agent_id>/. Of its 300 KB only these fields
// are read; site is the site's ID there.
type TRMMAgentDetail struct {
	AgentID         flexString   `json:"agent_id"`
	Hostname        flexString   `json:"hostname"`
	SiteID          flexInt      `json:"site"`
	SiteName        flexString   `json:"site_name"`
	MonitoringType  flexString   `json:"monitoring_type"`
	Plat            flexString   `json:"plat"`
	Goarch          flexString   `json:"goarch"`
	OperatingSystem flexString   `json:"operating_system"`
	Status          flexString   `json:"status"`
	Timezone        flexString   `json:"timezone"`
	LastSeen        flexString   `json:"last_seen"`
	PatchPolicy     *PatchPolicy `json:"effective_patch_policy"`
}

// ScriptAnswer is POST /scripts/<agent_id>/test/: the agent's result, or a
// word of TRMM's when there was none (timeout, natsdown).
type ScriptAnswer struct {
	// Word is TRMM's answer when it was a JSON string.
	Word     string
	Stdout   string
	Stderr   string
	Retcode  int64
	HasCode  bool
	ExecTime float64
}

func (a *ScriptAnswer) UnmarshalJSON(b []byte) error {
	b = bytes.TrimSpace(b)
	if len(b) > 0 && b[0] == '"' {
		var s string
		if err := json.Unmarshal(b, &s); err != nil {
			return err
		}
		a.Word = s
		return nil
	}
	var r struct {
		Stdout   flexString      `json:"stdout"`
		Stderr   flexString      `json:"stderr"`
		Retcode  json.RawMessage `json:"retcode"`
		ExecTime flexString      `json:"execution_time"`
	}
	if err := json.Unmarshal(b, &r); err != nil {
		return err
	}
	a.Stdout, a.Stderr = string(r.Stdout), string(r.Stderr)
	if len(r.Retcode) > 0 && string(r.Retcode) != "null" {
		var n flexInt
		_ = n.UnmarshalJSON(r.Retcode)
		a.Retcode, a.HasCode = int64(n), true
	}
	a.ExecTime, _ = strconv.ParseFloat(string(r.ExecTime), 64)
	return nil
}
