package fileshares

import (
	"encoding/json"
	"fmt"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit"
)

// KindServiceStopped is ADR-0076's file_server_service_stopped. share_changed
// counts the Security log's events 5142 to 5144 of the last two hours (it needs
// the Audit File Share policy on). fsrm_quota_high reads quota_list hourly.
const (
	KindServiceStopped = "file_server_service_stopped"
	KindShareChanged   = "share_changed"
	KindQuotaHigh      = "fsrm_quota_high"
)

// AlertKinds are the file-sharing alerts monitoring registers.
func AlertKinds() monitoring.ModuleAlerts {
	return monitoring.ModuleAlerts{
		Module: modules.FileShares,
		Kinds: []monitoring.ModuleKind{
			rolekit.ServiceStoppedKind(modules.FileShares, KindServiceStopped, "File server service stopped", "file_shares.status",
				func(data json.RawMessage) (string, error) {
					var st Status
					if err := json.Unmarshal(data, &st); err != nil {
						return "", monitoring.ErrUnknown
					}
					return st.ServiceState, nil
				}),
			rolekit.EventKind(modules.FileShares, KindShareChanged, "Share added, changed or removed", "file_shares.share_events", "share change(s)", "5142", "5143", "5144"),
			{
				Name: KindQuotaHigh, Label: "Folder quota nearly full", Module: modules.FileShares, Action: "file_shares.quota_list",
				Threshold: monitoring.ThresholdSpec{Used: true, Min: 50, Max: 100, Unit: "%"},
				Eval: func(data json.RawMessage, threshold *int) (monitoring.Verdict, error) {
					var q Quotas
					if err := json.Unmarshal(data, &q); err != nil || threshold == nil {
						return monitoring.Verdict{}, monitoring.ErrUnknown
					}
					n, worst := 0, 0
					for _, x := range q.Quotas {
						if x.Soft || x.Disabled || x.PercentUsed < *threshold {
							continue
						}
						n++
						worst = max(worst, x.PercentUsed)
					}
					return monitoring.Verdict{Holds: n > 0, Value: float64(worst), Detail: fmt.Sprintf("%d hard quota(s) are at or above %d%% used.", n, *threshold)}, nil
				},
			},
		},
		// Off by default (ADR-0076 section 9): routine on a busy estate.
		Defaults: []monitoring.DefaultPolicy{
			rolekit.ServiceStoppedDefault("service_stopped", "Files: server service stopped", KindServiceStopped, 15, monitoring.SeverityWarning, false),
			rolekit.EventDefault("share_changed", "Files: a share changed", KindShareChanged,
				"A share was added, changed or removed in the last two hours, by anyone, this console included. Off by default; needs the Audit File Share policy.", monitoring.SeverityWarning, false),
			{Key: "quota_high", Name: "Files: quota nearly full", Kind: KindQuotaHigh, Threshold: &ninetyFive, Severity: monitoring.SeverityWarning, Enabled: false,
				Description: "A hard folder quota is almost used up. Off by default."},
		},
	}
}

var ninetyFive = 95
