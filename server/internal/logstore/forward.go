package logstore

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// What forwarding reads from the store (ADR-0060, "Forwarding"). A forwarder
// walks blocks in the order they were stored, (transaction, id), up to an
// exact horizon: the oldest transaction still running. Every transaction below
// it has committed or rolled back, so no block can appear later behind a
// position; nothing rests on a clock.

// ForwardBlock is a stored block as a forwarder reads it.
type ForwardBlock struct {
	ID, TxID       int64
	DeviceID       uuid.UUID
	OrganizationID uuid.UUID
	SiteID         uuid.UUID
	Source         string
	Start, End     time.Time
	Count          int
	Codec          string
	Data           []byte
}

// ForwardFilter limits the blocks: organizations and sources; none listed is
// all.
type ForwardFilter struct {
	Organizations []uuid.UUID
	Sources       []string
}

// Identity is the store cluster's own identifier (pg_control_system), made by
// initdb: another one means the store was reset, restored from a dump or
// moved by pg_upgrade, and every position kept against the old one is moot.
func (s *Store) Identity(ctx context.Context) (string, error) {
	var id string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT system_identifier::text FROM pg_control_system()`).Scan(&id)
	})
	if err != nil {
		return "", s.unavailable(ctx, err)
	}
	return id, nil
}

// Horizon is the oldest transaction ID still running, read in a transaction
// that has written nothing (one with an ID counts itself as running), and
// xmax, one past the latest completed transaction ID.
func (s *Store) Horizon(ctx context.Context) (horizon, xmax int64, err error) {
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT pg_snapshot_xmin(pg_current_snapshot())::text::bigint,
			pg_snapshot_xmax(pg_current_snapshot())::text::bigint`).Scan(&horizon, &xmax)
	})
	if err != nil {
		return 0, 0, s.unavailable(ctx, err)
	}
	return horizon, xmax, nil
}

// BlocksAfter returns up to limit blocks after (txid, id) and below the
// horizon, in the order they were stored.
func (s *Store) BlocksAfter(ctx context.Context, txid, id, horizon int64, f ForwardFilter, limit int) ([]ForwardBlock, error) {
	var out []ForwardBlock
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		q := `SELECT id, tx_id, device_id, organization_id, site_id, source, start_time, end_time, event_count, codec, compressed_data
			FROM log_blocks WHERE (tx_id, id) > ($1, $2) AND tx_id < $3`
		args := []any{txid, id, horizon}
		if len(f.Organizations) > 0 {
			args = append(args, f.Organizations)
			q += fmt.Sprintf(" AND organization_id = ANY($%d)", len(args))
		}
		if len(f.Sources) > 0 {
			args = append(args, f.Sources)
			q += fmt.Sprintf(" AND source = ANY($%d)", len(args))
		}
		args = append(args, limit)
		q += fmt.Sprintf(" ORDER BY tx_id, id LIMIT $%d", len(args))
		rows, err := tx.Query(ctx, q, args...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var b ForwardBlock
			if err := rows.Scan(&b.ID, &b.TxID, &b.DeviceID, &b.OrganizationID, &b.SiteID, &b.Source, &b.Start, &b.End, &b.Count, &b.Codec, &b.Data); err != nil {
				return err
			}
			out = append(out, b)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, s.unavailable(ctx, err)
	}
	return out, nil
}

// Oldest is the first block the store still holds, in storing order; ok is
// false for an empty store. A position before it means the store dropped what
// the destination had not received.
func (s *Store) Oldest(ctx context.Context) (txid, id int64, start time.Time, ok bool, err error) {
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		e := tx.QueryRow(ctx, `SELECT tx_id, id, start_time FROM log_blocks ORDER BY tx_id, id LIMIT 1`).Scan(&txid, &id, &start)
		if errors.Is(e, pgx.ErrNoRows) {
			return nil
		}
		ok = e == nil
		return e
	})
	if err != nil {
		return 0, 0, time.Time{}, false, s.unavailable(ctx, err)
	}
	return txid, id, start, ok, nil
}

// EventsBetween counts the events the hourly facts hold between two times for
// the organizations (none listed is all): what a gap is measured with, since
// the blocks it lost are gone.
func (s *Store) EventsBetween(ctx context.Context, from, to time.Time, orgs []uuid.UUID) (int64, error) {
	var n int64
	if orgs == nil {
		orgs = []uuid.UUID{}
	}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT coalesce(sum(events), 0)::bigint FROM log_hourly_facts
			WHERE hour >= date_trunc('hour', $1::timestamptz) AND hour < date_trunc('hour', $2::timestamptz)
			  AND (cardinality($3::uuid[]) = 0 OR organization_id = ANY($3))`, from, to, orgs).Scan(&n)
	})
	if err != nil {
		return 0, s.unavailable(ctx, err)
	}
	return n, nil
}
