package rolekit

import (
	"encoding/json"
	"fmt"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

// EventWindow is what a role's hourly event-count snapshot answers: how many
// events of each ID its log holds from the last WindowHours hours. It carries
// counts, never the events, so an alert shows no name (alerts are visible to
// everyone who sees the device). Available is false when the log is off or
// absent: nothing is then judged, and the tab can say why.
type EventWindow struct {
	WindowHours int            `json:"windowHours"`
	Available   bool           `json:"available"`
	Counts      map[string]int `json:"counts"`
}

// EventKind is an alert kind that holds while the snapshot counts at least one
// event of the given IDs in its window. The snapshot is read hourly over a
// two-hour window, so the alert closes by itself about two hours after the
// last event (ADR-0076 section 9, amended: counts from a read, not a stream).
func EventKind(m modules.Module, name, label, action, what string, ids ...string) monitoring.ModuleKind {
	return monitoring.ModuleKind{
		Name: name, Label: label, Module: m, Action: action,
		Eval: func(data json.RawMessage, _ *int) (monitoring.Verdict, error) {
			var w EventWindow
			if err := json.Unmarshal(data, &w); err != nil {
				return monitoring.Verdict{}, monitoring.ErrUnknown
			}
			if !w.Available {
				return monitoring.Verdict{NotApplicable: true}, nil
			}
			n := 0
			for _, id := range ids {
				n += w.Counts[id]
			}
			return monitoring.Verdict{Holds: n > 0, Value: float64(n),
				Detail: fmt.Sprintf("%d %s in the last %d hours.", n, what, w.WindowHours)}, nil
		},
	}
}

// EventDefault is the default policy for an EventKind.
func EventDefault(key, name, kind, description, severity string, enabled bool) monitoring.DefaultPolicy {
	return monitoring.DefaultPolicy{Key: key, Name: name, Kind: kind, Description: description, Severity: severity, Enabled: enabled}
}
