package backup

import (
	"encoding/json"
	"fmt"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

// The alert kinds of ADR-0077 section 6. Six are judged from backup.status.
// backup_not_installed is too: the hourly status read also runs on a server
// without the feature, where it says so. Two come from backup.events, the
// hourly read of the last week of Windows' backup logs: a failure in Windows
// Server Backup's own log that no success has followed (a failure between two
// status reads), and an error in File History's logs on a desktop, the
// workstation rule. The events path is a windowed read, not a stream, so an
// alert opens at the next read and closes as the event leaves the window or a
// later success is seen.
const (
	KindFailed        = "backup_failed"
	KindOverdue       = "backup_overdue"
	KindTargetMissing = "backup_target_missing"
	KindTargetLow     = "backup_target_low_space"
	KindNotConfigured = "backup_not_configured"
	KindStuck         = "backup_stuck"
	KindNotInstalled  = "backup_not_installed"
	KindEventFailed   = "backup_event_failed"
	KindFileHistory   = "file_history_failed"
)

// failureWindow is how far back a Windows Server Backup failure counts for
// backup_event_failed; File History's own errors count over the whole read.
const failureWindow = 24 * time.Hour

// now is the clock of the stuck rule; tests replace it.
var now = time.Now

// snapshot reads the stored backup.status result. A computer without the
// feature has no backup to judge.
func snapshot(data json.RawMessage) (st Status, applicable bool, err error) {
	if err := json.Unmarshal(data, &st); err != nil {
		return st, false, monitoring.ErrUnknown
	}
	return st, st.Installed, nil
}

// eventsOf reads the stored backup.events result.
func eventsOf(data json.RawMessage) (Events, error) {
	var ev Events
	if err := json.Unmarshal(data, &ev); err != nil {
		return ev, monitoring.ErrUnknown
	}
	return ev, nil
}

// failureEvent is backup_event_failed's rule: a failure event (5 or 19) of
// Windows Server Backup in the last failureWindow with no success (4) after it.
// It applies to a server whose backup log is there.
func failureEvent(data json.RawMessage, _ *int) (monitoring.Verdict, error) {
	ev, err := eventsOf(data)
	if err != nil {
		return monitoring.Verdict{}, err
	}
	if ev.Workstation || !ev.WSBAvailable {
		return monitoring.Verdict{NotApplicable: true}, nil
	}
	var failed, succeeded *Event
	for i := range ev.Events {
		e := &ev.Events[i]
		if e.Product != ProductWSB {
			continue
		}
		switch e.ID {
		case EventBackupFailed, EventBackupFailed2:
			if now().Sub(e.At) <= failureWindow && (failed == nil || e.At.After(failed.At)) {
				failed = e
			}
		case EventBackupSucceeded:
			if succeeded == nil || e.At.After(succeeded.At) {
				succeeded = e
			}
		}
	}
	if failed == nil || (succeeded != nil && succeeded.At.After(failed.At)) {
		return monitoring.Verdict{Value: 0}, nil
	}
	return monitoring.Verdict{Holds: true, Value: 1,
		Detail: "A backup failed at " + failed.At.UTC().Format("2006-01-02 15:04") + " UTC with " + hr(failed.HResult) + ", and none has succeeded since."}, nil
}

// fileHistoryErrors is file_history_failed's rule: an error or critical event
// in File History's logs within the week the read covers (so it closes after
// seven quiet days). It applies to a desktop where those logs are on.
func fileHistoryErrors(data json.RawMessage, _ *int) (monitoring.Verdict, error) {
	ev, err := eventsOf(data)
	if err != nil {
		return monitoring.Verdict{}, err
	}
	if !ev.Workstation || !ev.FileHistoryAvailable {
		return monitoring.Verdict{NotApplicable: true}, nil
	}
	n := 0
	for _, e := range ev.Events {
		if e.Product == ProductFileHistory && e.Level <= 2 {
			n++
		}
	}
	return monitoring.Verdict{Holds: n > 0, Value: float64(n),
		Detail: fmt.Sprintf("File History logged %d error(s) in the last %d days.", n, ev.WindowDays)}, nil
}

// hr writes an HRESULT the way Windows does.
func hr(v *int64) string {
	if v == nil {
		return "unknown"
	}
	return fmt.Sprintf("0x%08X", *v&0xFFFFFFFF)
}

// judge wraps a rule so that a computer without the feature, or without a
// policy, is not applicable, and a snapshot that cannot be read is unknown.
func judge(needPolicy bool, rule func(Status, *int) (monitoring.Verdict, error)) func(json.RawMessage, *int) (monitoring.Verdict, error) {
	return func(data json.RawMessage, threshold *int) (monitoring.Verdict, error) {
		st, ok, err := snapshot(data)
		switch {
		case err != nil:
			return monitoring.Verdict{}, err
		case !ok || (needPolicy && !st.Configured):
			return monitoring.Verdict{NotApplicable: true}, nil
		}
		return rule(st, threshold)
	}
}

// AlertKinds are the Windows Backup alerts monitoring registers.
func AlertKinds() monitoring.ModuleAlerts {
	const action = "windows_backup.status"
	return monitoring.ModuleAlerts{
		Module: modules.WindowsBackup,
		Kinds: []monitoring.ModuleKind{{
			Name: KindFailed, Label: "Last backup failed", Module: modules.WindowsBackup, Action: action,
			Eval: judge(true, func(st Status, _ *int) (monitoring.Verdict, error) {
				failed := st.LastFailure != nil && (st.LastSuccess == nil || st.LastFailure.After(*st.LastSuccess))
				return monitoring.Verdict{Holds: failed, Value: 1,
					Detail: "The last backup failed with " + hr(st.LastResultHR) + "."}, nil
			}),
		}, {
			Name: KindOverdue, Label: "No recent successful backup", Module: modules.WindowsBackup, Action: action,
			Threshold: monitoring.ThresholdSpec{Used: true, Min: 1, Max: 100, Unit: "days"},
			Eval: judge(true, func(st Status, threshold *int) (monitoring.Verdict, error) {
				switch {
				case threshold == nil:
					return monitoring.Verdict{}, monitoring.ErrUnknown
				case st.LastSuccessAgeDays == nil:
					return monitoring.Verdict{Holds: true, Value: float64(*threshold), Detail: "No successful backup is on record."}, nil
				}
				age := *st.LastSuccessAgeDays
				return monitoring.Verdict{Holds: age >= *threshold, Value: float64(age),
					Detail: fmt.Sprintf("The last successful backup was %d days ago.", age)}, nil
			}),
		}, {
			Name: KindTargetMissing, Label: "Backup target not found", Module: modules.WindowsBackup, Action: action, Grace: true,
			Eval: judge(true, func(st Status, _ *int) (monitoring.Verdict, error) {
				missing := 0
				for _, t := range st.Targets {
					if !t.Online {
						missing++
					}
				}
				return monitoring.Verdict{Holds: missing > 0, Value: float64(missing), Detail: "A backup target cannot be reached."}, nil
			}),
		}, {
			Name: KindTargetLow, Label: "Backup target nearly full", Module: modules.WindowsBackup, Action: action,
			Threshold: monitoring.ThresholdSpec{Used: true, Min: 1, Max: 90, Unit: "% free"},
			Eval: judge(true, func(st Status, threshold *int) (monitoring.Verdict, error) {
				if threshold == nil {
					return monitoring.Verdict{}, monitoring.ErrUnknown
				}
				lowest, known := 100.0, false
				for _, t := range st.Targets {
					if t.FreeBytes != nil && t.TotalBytes != nil && *t.TotalBytes > 0 {
						known = true
						lowest = min(lowest, 100*float64(*t.FreeBytes)/float64(*t.TotalBytes))
					}
				}
				if !known {
					return monitoring.Verdict{}, monitoring.ErrUnknown
				}
				return monitoring.Verdict{Holds: lowest < float64(*threshold), Value: lowest,
					Detail: fmt.Sprintf("A backup target has %.0f%% free.", lowest)}, nil
			}),
		}, {
			Name: KindNotInstalled, Label: "Windows Server Backup not installed", Module: modules.WindowsBackup, Action: action,
			Eval: func(data json.RawMessage, _ *int) (monitoring.Verdict, error) {
				var st Status
				if err := json.Unmarshal(data, &st); err != nil {
					return monitoring.Verdict{}, monitoring.ErrUnknown
				}
				return monitoring.Verdict{Holds: !st.Installed, Value: 1, Detail: "This server does not have the Windows Server Backup feature."}, nil
			},
		}, {
			Name: KindEventFailed, Label: "Backup failure in the backup log", Module: modules.WindowsBackup, Action: "windows_backup.events", Eval: failureEvent,
		}, {
			Name: KindFileHistory, Label: "File History errors", Module: modules.WindowsBackup, Action: "windows_backup.events", Eval: fileHistoryErrors,
		}, {
			Name: KindNotConfigured, Label: "Backup not configured", Module: modules.WindowsBackup, Action: action, Grace: true,
			Eval: judge(false, func(st Status, _ *int) (monitoring.Verdict, error) {
				return monitoring.Verdict{Holds: !st.Configured, Value: 1, Detail: "Windows Server Backup is installed but has no policy."}, nil
			}),
		}, {
			Name: KindStuck, Label: "Backup running too long", Module: modules.WindowsBackup, Action: action,
			Threshold: monitoring.ThresholdSpec{Used: true, Min: 1, Max: 100, Unit: "hours"},
			Eval: judge(false, func(st Status, threshold *int) (monitoring.Verdict, error) {
				if threshold == nil {
					return monitoring.Verdict{}, monitoring.ErrUnknown
				}
				if !st.Running || st.Job == nil || st.Job.StartTime == nil {
					return monitoring.Verdict{Value: 0}, nil
				}
				hours := now().Sub(*st.Job.StartTime).Hours()
				return monitoring.Verdict{Holds: hours >= float64(*threshold), Value: hours,
					Detail: fmt.Sprintf("A backup job has been running for %.0f hours.", hours)}, nil
			}),
		}},
		// ADR-0077's server rules that backup.status serves. "Not
		// configured" starts off: many customers back servers up with
		// another product.
		Defaults: []monitoring.DefaultPolicy{
			{Key: "failed", Name: "Backup: last backup failed", Kind: KindFailed, Severity: monitoring.SeverityCritical, Enabled: true,
				Description: "The last Windows Server Backup run failed and no success has followed."},
			{Key: "target_missing", Name: "Backup: target not found", Kind: KindTargetMissing, Minutes: 60, Severity: monitoring.SeverityCritical, Enabled: true,
				Description: "A backup target has been offline or missing for an hour."},
			{Key: "overdue_2", Name: "Backup: no successful backup in 2 days", Kind: KindOverdue, Threshold: intp(2), Severity: monitoring.SeverityWarning, Enabled: true,
				Description: "No Windows Server Backup run has succeeded for 2 days."},
			{Key: "low_space_10", Name: "Backup: target nearly full (under 10% free)", Kind: KindTargetLow, Threshold: intp(10), Severity: monitoring.SeverityWarning, Enabled: true,
				Description: "A backup target has under 10% free space."},
			{Key: "stuck_12h", Name: "Backup: running too long", Kind: KindStuck, Threshold: intp(12), Severity: monitoring.SeverityWarning, Enabled: true,
				Description: "A backup job has been running for more than 12 hours."},
			{Key: "not_installed", Name: "Backup: feature not installed on a server", Kind: KindNotInstalled, Severity: monitoring.SeverityWarning,
				Description: "A server does not have Windows Server Backup. Off by default: servers backed up by another product would alert."},
			{Key: "event_failed", Name: "Backup: a failure in the backup log (servers)", Kind: KindEventFailed, Severity: monitoring.SeverityCritical,
				Description: "The backup log shows a failure in the last day and no success since. Off by default: the failure rule above also catches it, and this one sees a failure between two status reads."},
			{Key: "file_history", Name: "Backup: File History errors (workstations)", Kind: KindFileHistory, Severity: monitoring.SeverityWarning,
				Description: "File History logged an error in the last 7 days. Off by default: a laptop away from its drive logs errors that are normal."},
			{Key: "not_configured", Name: "Backup: not configured on a server", Kind: KindNotConfigured, Minutes: 1440, Severity: monitoring.SeverityWarning,
				Description: "Windows Server Backup is installed with no policy for a day. Off by default: servers backed up by another product would alert."},
		},
	}
}

func intp(n int) *int { return &n }
