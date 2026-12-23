// Package devicecounts keeps the monthly facts device counts are billed from
// (ADR-0122). Triggers on the devices table record each change as it happens;
// this package records the devices nothing happened to, so that a computer
// that is switched off all month still counts as enrolled, and forgets months
// past their retention. The report that reads the facts is in package reports.
package devicecounts

import (
	"context"
	"log/slog"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

const (
	// KeepMonths is how many months of counts are kept besides the current
	// one.
	KeepMonths = 36
	// every is how often the current month is brought up to date.
	every = time.Hour
)

// Month is the first day of t's calendar month in UTC, the month a count
// belongs to.
func Month(t time.Time) time.Time {
	y, m, _ := t.UTC().Date()
	return time.Date(y, m, 1, 0, 0, 0, 0, time.UTC)
}

// Oldest is the earliest month still kept at now.
func Oldest(now time.Time) time.Time { return Month(now).AddDate(0, -KeepMonths, 0) }

// Recorder records the current month.
type Recorder struct {
	db  *database.DB
	log *slog.Logger
	now func() time.Time
}

// New returns a Recorder.
func New(db *database.DB, log *slog.Logger) *Recorder {
	return &Recorder{db: db, log: log, now: time.Now}
}

// Run records at once and then every hour until ctx ends.
func (r *Recorder) Run(ctx context.Context) {
	tick := time.NewTicker(every)
	defer tick.Stop()
	for {
		if err := r.Record(ctx); err != nil && ctx.Err() == nil {
			r.log.Error("device counts: recording the month failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
	}
}

// Record records every enrolled device in the current month and drops the
// devices of months past retention. It may run any number of times, and on
// several servers at once.
func (r *Recorder) Record(ctx context.Context) error {
	now := r.now().UTC()
	return r.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO device_count_months (month, recorded_from) VALUES ($1, $2)
			ON CONFLICT (month) DO NOTHING`, Month(now), now); err != nil {
			return err
		}
		// The same order on every server, so that two cannot deadlock.
		if _, err := tx.Exec(ctx, `SELECT easyrmm_record_device_month(d, $1) FROM
			(SELECT * FROM devices WHERE enrolled_at < $2 ORDER BY id) d`, now, Month(now).AddDate(0, 1, 0)); err != nil {
			return err
		}
		// A device counts in one organization a month, the one it ends the
		// month in. A move that committed while the statement above ran can
		// leave the old organization's row written again: it goes here.
		if _, err := tx.Exec(ctx, `DELETE FROM device_months m USING devices d
			WHERE m.month = $1 AND m.device_id = d.id AND m.organization_id <> d.organization_id`, Month(now)); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `DELETE FROM device_months WHERE month < $1`, Oldest(now))
		return err
	})
}
