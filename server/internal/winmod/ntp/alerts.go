package ntp

import (
	"encoding/json"
	"fmt"
	"math"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

// The alert kinds that read ntp.status (ADR-0086, amendment 1). The module has no role, so no default policy is made:
// a policy for a kind is made at an organization or site like any other.
const (
	// KindClockDrift holds when the clock is at least the threshold, in seconds, away from its source.
	KindClockDrift = "ntp_clock_drift"
	// KindNotSynced holds when the time service is not running, or has no source to follow. The policy's minutes are
	// the grace: a computer that has just started needs a little time to sync.
	KindNotSynced = "ntp_not_synced"
)

// freeRunning are the sources w32tm names when it follows no one.
var freeRunning = []string{"local cmos clock", "free-running system clock"}

func parse(data json.RawMessage) (Status, error) {
	var st Status
	if err := json.Unmarshal(data, &st); err != nil {
		return st, monitoring.ErrUnknown
	}
	return st, nil
}

// NotSynced says why a computer's time service follows no source, or "" when it does. Unknown states say "".
func NotSynced(st Status) string {
	state := strings.ToLower(st.Service.State)
	switch {
	case state == "notinstalled":
		return "The Windows Time service is not installed."
	case state != "" && state != "running" && state != "unknown":
		return "The Windows Time service is " + state + "."
	case state == "running":
		src := strings.ToLower(st.Service.Source)
		if src == "" {
			return "The Windows Time service reports no time source."
		}
		for _, f := range freeRunning {
			if strings.Contains(src, f) {
				return "The Windows Time service follows no source (" + st.Service.Source + ")."
			}
		}
	}
	return ""
}

// AlertKinds are the NTP alerts monitoring registers.
func AlertKinds() monitoring.ModuleAlerts {
	secs := monitoring.ThresholdSpec{Used: true, Min: 1, Max: 100, Unit: "seconds"}
	return monitoring.ModuleAlerts{
		Module: modules.NTP,
		Kinds: []monitoring.ModuleKind{{
			Name: KindClockDrift, Label: "Clock drift", Module: modules.NTP, Action: "ntp.status", Threshold: secs,
			Eval: func(data json.RawMessage, threshold *int) (monitoring.Verdict, error) {
				st, err := parse(data)
				if err != nil || threshold == nil || st.Service.OffsetMs == nil {
					return monitoring.Verdict{}, monitoring.ErrUnknown
				}
				off := *st.Service.OffsetMs
				// Only the size is used: the service's sign convention is not relied on.
				s := math.Abs(off) / 1000
				return monitoring.Verdict{
					Holds: s >= float64(*threshold), Value: math.Round(s*1000) / 1000,
					Detail: fmt.Sprintf("The clock is %.1f seconds away from its time source. Past 300 seconds the server refuses the agent.", s),
				}, nil
			},
		}, {
			Name: KindNotSynced, Label: "Clock not synchronized", Module: modules.NTP, Action: "ntp.status", Grace: true,
			Eval: func(data json.RawMessage, _ *int) (monitoring.Verdict, error) {
				st, err := parse(data)
				if err != nil {
					return monitoring.Verdict{}, err
				}
				why := NotSynced(st)
				return monitoring.Verdict{Holds: why != "", Value: 1, Detail: why + " Set a time source for this computer on the Time tab."}, nil
			},
		}},
	}
}
