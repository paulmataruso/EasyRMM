package devices

import (
	"context"
	"encoding/json"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The list columns of ADR-0078 (compliance), ADR-0074 (Defender) and ADR-0077 (backup). Each reads what is already
// stored (results and module snapshots) and sends no job. A column is set only for a caller who may see that module
// on the device, and a device with nothing stored has none.

// ComplianceCell is a computer's stored compliance results, in the packs its organization selected.
type ComplianceCell struct {
	// Failing counts the results that do not meet; Total counts all of them.
	Failing   int       `json:"failing"`
	Total     int       `json:"total"`
	CheckedAt time.Time `json:"checkedAt"`
}

// Defender states of a list column (Query.Defender).
const (
	DefenderProtected = "protected" // real-time protection and Tamper Protection on, signatures current
	DefenderPassive   = "passive"   // another antivirus is the active one
	DefenderOff       = "off"       // real-time protection is off
	DefenderTamperOff = "tamper_off"
	DefenderOld       = "signatures_old" // signatures a week old or more
	// DefenderAttention is a filter only: off, tamper_off or signatures_old.
	DefenderAttention = "attention"
)

// Backup states of a list column (Query.Backup), as the Backup card has them (ADR-0077).
const (
	BackupOK            = "ok"
	BackupStale         = "stale"
	BackupFailed        = "failed"
	BackupOverdue       = "overdue"
	BackupNotConfigured = "not_configured"
	// BackupAttention is a filter only: failed, overdue or not_configured.
	BackupAttention = "attention"
)

// signaturesOldDays is the age at which Defender's signatures show as old, the alert default (ADR-0074 section 7).
const signaturesOldDays = 7

func validDefenderFilter(v string) bool {
	switch v {
	case "", DefenderProtected, DefenderPassive, DefenderOff, DefenderTamperOff, DefenderOld, DefenderAttention:
		return true
	}
	return false
}

func validBackupFilter(v string) bool {
	switch v {
	case "", BackupOK, BackupStale, BackupFailed, BackupOverdue, BackupNotConfigured, BackupAttention:
		return true
	}
	return false
}

func checkSecurityFilters(q Query) error {
	if !validDefenderFilter(q.Defender) {
		return apperr.Invalid("defender", "Use protected, passive, off, tamper_off, signatures_old or attention.")
	}
	if !validBackupFilter(q.Backup) {
		return apperr.Invalid("backup", "Use ok, stale, failed, overdue, not_configured or attention.")
	}
	return nil
}

func defenderState(data []byte) string {
	var st struct {
		RealTime *bool  `json:"realTimeProtectionEnabled"`
		Tamper   *bool  `json:"tamperProtected"`
		Mode     string `json:"runningMode"`
		SigAge   *int   `json:"signatureAgeDays"`
	}
	if json.Unmarshal(data, &st) != nil {
		return ""
	}
	switch {
	case strings.Contains(strings.ToLower(st.Mode), "passive"):
		return DefenderPassive
	case st.RealTime != nil && !*st.RealTime:
		return DefenderOff
	case st.Tamper != nil && !*st.Tamper:
		return DefenderTamperOff
	case st.SigAge != nil && *st.SigAge >= signaturesOldDays:
		return DefenderOld
	case st.RealTime == nil:
		return ""
	}
	return DefenderProtected
}

// backupState mirrors the Backup card's states (backup.classify); "" is no state to show.
func backupState(role string, data []byte, at time.Time) string {
	var st struct {
		Installed   bool       `json:"installed"`
		Configured  bool       `json:"configured"`
		LastSuccess *time.Time `json:"lastSuccess"`
		LastFailure *time.Time `json:"lastFailure"`
	}
	if len(data) == 0 || json.Unmarshal(data, &st) != nil || role == "not_installed" || !st.Installed {
		return ""
	}
	switch {
	case !st.Configured:
		return BackupNotConfigured
	case st.LastFailure != nil && (st.LastSuccess == nil || st.LastFailure.After(*st.LastSuccess)):
		return BackupFailed
	case st.LastSuccess == nil || at.Sub(*st.LastSuccess) >= 48*time.Hour:
		return BackupOverdue
	case at.Sub(*st.LastSuccess) >= 24*time.Hour:
		return BackupStale
	}
	return BackupOK
}

func matchesDefender(state, filter string) bool {
	switch filter {
	case "":
		return true
	case DefenderAttention:
		return state == DefenderOff || state == DefenderTamperOff || state == DefenderOld
	}
	return state == filter
}

func matchesBackup(state, filter string) bool {
	switch filter {
	case "":
		return true
	case BackupAttention:
		return state == BackupFailed || state == BackupOverdue || state == BackupNotConfigured
	}
	return state == filter
}

// attachSecurity sets the compliance, Defender and backup cells of the listed devices and, with a filter, keeps the
// devices that match it. A device whose cell the caller may not see never matches a filter on it.
func (s *Service) attachSecurity(ctx context.Context, c access.Caller, tx pgx.Tx, list *[]*Device, q Query) error {
	if len(*list) == 0 {
		return nil
	}
	ids := make([]uuid.UUID, len(*list))
	for i, d := range *list {
		ids[i] = d.ID
	}
	comp := map[uuid.UUID]*ComplianceCell{}
	rows, err := tx.Query(ctx, `SELECT r.device_id, count(*) FILTER (WHERE r.state = ANY ($2::text[])), count(*), max(r.checked_at)
		FROM compliance_results r
		JOIN compliance_org_settings s ON s.organization_id = r.organization_id AND s.enabled
		WHERE r.device_id = ANY ($1) AND `+compliance.SelectedSQL+` GROUP BY r.device_id`, ids, complianceFailingStates)
	if err != nil {
		return err
	}
	for rows.Next() {
		var id uuid.UUID
		var cell ComplianceCell
		if err := rows.Scan(&id, &cell.Failing, &cell.Total, &cell.CheckedAt); err != nil {
			rows.Close()
			return err
		}
		comp[id] = &cell
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	type snap struct {
		defender, backup []byte
		backupRole       string
	}
	snaps := map[uuid.UUID]*snap{}
	rows, err = tx.Query(ctx, `SELECT s.device_id, s.action, s.data,
			coalesce((SELECT r->>'state' FROM jsonb_array_elements(d.roles) r WHERE r->>'name' = 'windows_backup' LIMIT 1), '')
		FROM windows_module_snapshots s JOIN devices d ON d.id = s.device_id
		WHERE s.device_id = ANY ($1) AND s.params_hash = '' AND s.action IN ('defender.status', 'windows_backup.status')`, ids)
	if err != nil {
		return err
	}
	for rows.Next() {
		var id uuid.UUID
		var action, role string
		var data []byte
		if err := rows.Scan(&id, &action, &data, &role); err != nil {
			rows.Close()
			return err
		}
		sn := snaps[id]
		if sn == nil {
			sn = &snap{}
			snaps[id] = sn
		}
		if action == "defender.status" {
			sn.defender = data
		} else {
			sn.backup, sn.backupRole = data, role
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	now := time.Now()
	kept := (*list)[:0]
	for _, d := range *list {
		site := rbac.Site(d.OrganizationID, d.SiteID)
		if c.Can(rbac.PermComplianceView, site) {
			d.Compliance = comp[d.ID]
		}
		if sn := snaps[d.ID]; sn != nil {
			if c.Can(rbac.PermDefenderView, site) {
				if st := defenderState(sn.defender); st != "" {
					d.Defender = &st
				}
			}
			if c.Can(rbac.PermBackupView, site) && sn.backupRole != "" {
				if st := backupState(sn.backupRole, sn.backup, now); st != "" {
					d.Backup = &st
				}
			}
		}
		if q.Defender != "" && (d.Defender == nil || !matchesDefender(*d.Defender, q.Defender)) {
			continue
		}
		if q.Backup != "" && (d.Backup == nil || !matchesBackup(*d.Backup, q.Backup)) {
			continue
		}
		kept = append(kept, d)
	}
	*list = kept
	return nil
}
