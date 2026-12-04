package logstore

import (
	"context"
	"fmt"
	"slices"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/logblock"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// RetentionDays are the lengths of time an organization may keep logs for.
var RetentionDays = []int{7, 14, 30, 60, 90, 180, 365}

// DefaultRetentionDays is 30: what an organization keeps unless a super
// administrator says otherwise.
const DefaultRetentionDays = 30

// ForwardClass is the class of an organization that forwards only: its blocks
// are stored until every destination has passed them and at most seven days,
// and searches and the console never read them.
const ForwardClass = "forward"

// IngestPolicy is what the main database says about an organization's logs
// (ADR-0060, settings logs.retention, logs.mode, logs.deviceQuota and
// logs.organizationQuota).
type IngestPolicy struct {
	// RetentionDays is one of RetentionDays; Forward stores nothing for
	// searches: blocks go in the forward class.
	RetentionDays int
	Forward       bool
	// DeviceDailyBytes is the most compressed bytes one device stores in 24
	// hours; OrganizationDailyBytes bounds the organization's devices
	// together, 0 for no bound.
	DeviceDailyBytes       int64
	OrganizationDailyBytes int64
}

// DefaultPolicy is 30 days in the store, the device limit, no organization one.
func DefaultPolicy() IngestPolicy {
	return IngestPolicy{RetentionDays: DefaultRetentionDays, DeviceDailyBytes: DailyBytes}
}

// Class is the retention class blocks go into under the policy.
func (p IngestPolicy) Class() string {
	if p.Forward {
		return ForwardClass
	}
	if !slices.Contains(RetentionDays, p.RetentionDays) {
		return fmt.Sprintf("d%d", DefaultRetentionDays)
	}
	return fmt.Sprintf("d%d", p.RetentionDays)
}

// PolicySource gives an organization's policy; the main database's settings
// implement it. A source that fails leaves the default in place for that
// batch, never refuses the device's logs for a settings problem.
type PolicySource interface {
	IngestPolicy(ctx context.Context, org uuid.UUID) (IngestPolicy, error)
}

// SetPolicies has ingest ask where an organization's retention, mode and
// quotas are set.
func (s *Store) SetPolicies(p PolicySource) { s.policies = p }

func (s *Store) policyFor(ctx context.Context, org uuid.UUID) IngestPolicy {
	if s.policies == nil {
		return DefaultPolicy()
	}
	p, err := s.policies.IngestPolicy(ctx, org)
	if err != nil {
		s.log.Warn("log store: an organization's log settings could not be read; the defaults apply", "organization_id", org, "error", err)
		return DefaultPolicy()
	}
	if p.DeviceDailyBytes <= 0 {
		p.DeviceDailyBytes = DailyBytes
	}
	return p
}

// PurgeDevice deletes every block and fact of a device, and returns what it
// deleted. The device's stream position stays, so that a repeat of a block
// the agent still holds is not stored again.
func (s *Store) PurgeDevice(ctx context.Context, device uuid.UUID) (blocks, events int64, err error) {
	if !s.Ready() {
		return 0, 0, ErrUnavailable
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT blocks_deleted, events_deleted FROM easyrmm_logs_purge_device($1)`, device).Scan(&blocks, &events)
	})
	if err != nil {
		return 0, 0, s.unavailable(ctx, err)
	}
	return blocks, events, nil
}

// PurgeDeviceIn deletes a device's blocks, facts and detections of one
// organization: what a device moved to another organization left behind. What
// it collected for the organization it is in now stays.
func (s *Store) PurgeDeviceIn(ctx context.Context, device, org uuid.UUID) (blocks, events int64, err error) {
	if !s.Ready() {
		return 0, 0, ErrUnavailable
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT blocks_deleted, events_deleted FROM easyrmm_logs_purge_device_org($1, $2)`, device, org).Scan(&blocks, &events)
	})
	if err != nil {
		return 0, 0, s.unavailable(ctx, err)
	}
	return blocks, events, nil
}

// PurgeScope deletes every block, fact and detection of an organization or a
// site ("organization" or "site"), and returns what it deleted. The log store
// is not asked who the scope was: a purge of logs the main database no longer
// knows is a super administrator's, and of one it just deleted the worker's.
func (s *Store) PurgeScope(ctx context.Context, kind string, id uuid.UUID) (blocks, events int64, err error) {
	if !s.Ready() {
		return 0, 0, ErrUnavailable
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT blocks_deleted, events_deleted FROM easyrmm_logs_purge_scope($1, $2)`, kind, id).Scan(&blocks, &events)
	})
	if err != nil {
		return 0, 0, s.unavailable(ctx, err)
	}
	return blocks, events, nil
}

// OrganizationUsage is what an organization's devices stored in the last 24
// hours and in all (compressed bytes), and the blocks held, for the console.
type OrganizationUsage struct {
	Organization uuid.UUID `json:"organizationId"`
	Day          int64     `json:"dayBytes"`
	Total        int64     `json:"totalBytes"`
	Blocks       int64     `json:"blocks"`
}

// Usage lists each organization's use of the store.
func (s *Store) Usage(ctx context.Context) ([]OrganizationUsage, error) {
	if !s.Ready() {
		return nil, ErrUnavailable
	}
	var out []OrganizationUsage
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT organization_id,
				coalesce(sum(octet_length(compressed_data)) FILTER (WHERE received_at > now() - interval '24 hours'), 0)::bigint,
				coalesce(sum(octet_length(compressed_data)), 0)::bigint, count(*)::bigint
			FROM log_blocks GROUP BY organization_id ORDER BY 3 DESC`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var u OrganizationUsage
			if err := rows.Scan(&u.Organization, &u.Day, &u.Total, &u.Blocks); err != nil {
				return err
			}
			out = append(out, u)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, s.unavailable(ctx, err)
	}
	return out, nil
}

// facts are the hourly counts kept beside a block: none for an organization
// that forwards only, whose logs searches and the console never show.
func facts(s *logblock.Sealed, p IngestPolicy) []logblock.HourFact {
	if p.Forward {
		return nil
	}
	return s.Facts.Hourly
}
