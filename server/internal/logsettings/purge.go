package logsettings

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// Store is what purging and usage need of the log store.
type Store interface {
	PurgeDevice(ctx context.Context, device uuid.UUID) (blocks, events int64, err error)
	Usage(ctx context.Context) ([]logstore.OrganizationUsage, error)
	State(ctx context.Context) logstore.SpaceState
	Ready() bool
}

// DeviceOrganization is the organization and site of a device, for the
// caller's permission check; not found where the device does not exist.
func (s *Service) DeviceOrganization(ctx context.Context, device uuid.UUID) (org, site uuid.UUID, name string, err error) {
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id, name FROM devices WHERE id = $1`, device).Scan(&org, &site, &name)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, uuid.Nil, "", apperr.NotFound()
	}
	return org, site, name, err
}

// PurgeResult is what a purge deleted.
type PurgeResult struct {
	Blocks int64 `json:"blocks"`
	Events int64 `json:"events"`
}

// PurgeDevice deletes a device's collected logs from the store and audits it
// (logs.purged, with the counts). The caller has checked org.manage for the
// device's organization. Logs of a device that is gone are purged the same
// way, by its ID (they are orphaned until retention ends or a super
// administrator purges them).
func (s *Service) PurgeDevice(ctx context.Context, st Store, actor audit.Actor, device, org uuid.UUID, label string) (PurgeResult, error) {
	if st == nil || !st.Ready() {
		return PurgeResult{}, logstore.ErrUnavailable
	}
	blocks, events, err := st.PurgeDevice(ctx, device)
	if err != nil {
		return PurgeResult{}, err
	}
	err = s.audit.Record(ctx, audit.Event{Actor: actor, Action: "logs.purged", TargetType: "device", TargetID: device.String(),
		OrganizationID: org, DeviceID: device, Outcome: audit.Success,
		Details: map[string]any{"blocks": blocks, "events": events, "device": label}})
	return PurgeResult{Blocks: blocks, Events: events}, err
}

// OrganizationUsage is one organization's use of the store with its name and
// what is in effect for it.
type OrganizationUsage struct {
	logstore.OrganizationUsage
	Name      string    `json:"name"`
	Effective Effective `json:"effective"`
}

// Usage lists the organizations' use of the store, largest first, with the
// settings in effect for each; organizations that stored nothing are listed
// after, with zeros.
func (s *Service) Usage(ctx context.Context, st Store) ([]OrganizationUsage, error) {
	if st == nil || !st.Ready() {
		return nil, logstore.ErrUnavailable
	}
	used, err := st.Usage(ctx)
	if err != nil {
		return nil, err
	}
	byOrg := map[uuid.UUID]logstore.OrganizationUsage{}
	for _, u := range used {
		byOrg[u.Organization] = u
	}
	var out []OrganizationUsage
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		p, _, err := load(ctx, tx, nil)
		if err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT o.id, o.name, l.retention_days, l.mode, l.device_daily_bytes, l.organization_daily_bytes
			FROM organizations o LEFT JOIN log_settings l ON l.organization_id = o.id ORDER BY o.name`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			var name string
			var v Values
			if err := rows.Scan(&id, &name, &v.RetentionDays, &v.Mode, &v.DeviceDailyBytes, &v.OrganizationDailyBytes); err != nil {
				return err
			}
			u := byOrg[id]
			u.Organization = id
			out = append(out, OrganizationUsage{OrganizationUsage: u, Name: name, Effective: resolve(resolve(builtin(), p), v)})
		}
		return rows.Err()
	})
	// Largest first.
	for i := 1; i < len(out); i++ {
		for j := i; j > 0 && out[j].Total > out[j-1].Total; j-- {
			out[j], out[j-1] = out[j-1], out[j]
		}
	}
	return out, err
}
