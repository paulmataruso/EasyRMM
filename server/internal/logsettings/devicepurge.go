package logsettings

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A device moved to another organization leaves its earlier collected logs
// with the organization that held it (ADR-0060). The move dialog can ask for
// them to be deleted: the request waits seven days (devices.LogPurgeDelay), can
// be canceled by someone who manages that organization, and is then carried
// out here, audited with the counts.

// ScheduledPurge is a device's logs of one organization, set to be deleted.
type ScheduledPurge struct {
	ID               uuid.UUID `json:"id"`
	DeviceID         uuid.UUID `json:"deviceId"`
	DeviceName       string    `json:"deviceName"`
	OrganizationID   uuid.UUID `json:"organizationId"`
	OrganizationName string    `json:"organizationName"`
	RequestedBy      string    `json:"requestedBy"`
	RequestedAt      time.Time `json:"requestedAt"`
	DueAt            time.Time `json:"dueAt"`
	// ReadOnly says the caller manages the organization the device is in now,
	// not the one whose logs would go: they see who asked and when, and cannot
	// cancel it.
	ReadOnly bool `json:"readOnly,omitempty"`
}

// ScheduledPurges lists the purges waiting, soonest first: those the caller may
// cancel (org.manage on the organization whose logs they would delete) and,
// read-only, those of a device in an organization the caller manages (the one it
// moved to). device narrows the list to one device.
func (s *Service) ScheduledPurges(ctx context.Context, c access.Caller, device uuid.UUID) ([]ScheduledPurge, error) {
	var out []ScheduledPurge
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT p.id, p.device_id, p.device_name, p.organization_id, p.organization_name, p.requested_by, p.requested_at, p.due_at,
				d.organization_id
			FROM log_device_purges p LEFT JOIN devices d ON d.id = p.device_id
			WHERE $1 = '00000000-0000-0000-0000-000000000000'::uuid OR p.device_id = $1 ORDER BY p.due_at`, device)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var p ScheduledPurge
			var now *uuid.UUID
			if err := rows.Scan(&p.ID, &p.DeviceID, &p.DeviceName, &p.OrganizationID, &p.OrganizationName, &p.RequestedBy, &p.RequestedAt, &p.DueAt, &now); err != nil {
				return err
			}
			switch {
			case c.Can(rbac.PermOrgManage, rbac.Org(p.OrganizationID)):
				out = append(out, p)
			case now != nil && c.Can(rbac.PermOrgManage, rbac.Org(*now)):
				p.ReadOnly = true
				out = append(out, p)
			}
		}
		return rows.Err()
	})
	return out, err
}

// CancelScheduledPurge removes a waiting purge and audits it. Someone who does
// not manage the organization is told the purge is not there.
func (s *Service) CancelScheduledPurge(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var p ScheduledPurge
		err := tx.QueryRow(ctx, `SELECT device_id, device_name, organization_id, organization_name FROM log_device_purges WHERE id = $1 FOR UPDATE`, id).
			Scan(&p.DeviceID, &p.DeviceName, &p.OrganizationID, &p.OrganizationName)
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && !c.Can(rbac.PermOrgManage, rbac.Org(p.OrganizationID))) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM log_device_purges WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "logs.purge_canceled", Outcome: audit.Success,
			OrganizationID: p.OrganizationID, DeviceID: p.DeviceID, TargetType: "device", TargetID: p.DeviceID.String(),
			Details: map[string]any{"device": p.DeviceName, "organization": p.OrganizationName}})
	})
}

// purgeDueDevices deletes the logs of the devices' purges that came due, each
// in a transaction of its own. One that fails stays for the next pass.
func (s *Service) purgeDueDevices(ctx context.Context, st Store) error {
	for ctx.Err() == nil {
		done := false
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			var id, device, org uuid.UUID
			var name, orgName string
			err := tx.QueryRow(ctx, `SELECT id, device_id, organization_id, device_name, organization_name FROM log_device_purges
				WHERE due_at <= now() ORDER BY due_at LIMIT 1 FOR UPDATE SKIP LOCKED`).Scan(&id, &device, &org, &name, &orgName)
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			if err != nil {
				return err
			}
			blocks, events, perr := st.PurgeDeviceIn(ctx, device, org)
			if perr != nil {
				return perr
			}
			if err := s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("log purges"), Action: "logs.purged", Outcome: audit.Success,
				OrganizationID: org, DeviceID: device, TargetType: "device", TargetID: device.String(),
				Details: map[string]any{"blocks": blocks, "events": events, "device": name, "organization": orgName, "moved": true}}); err != nil {
				return err
			}
			_, err = tx.Exec(ctx, `DELETE FROM log_device_purges WHERE id = $1`, id)
			done = err == nil
			return err
		})
		if err != nil || !done {
			return err
		}
	}
	return ctx.Err()
}
