// Package logdetect turns the log clears the log store saw (Security 1102,
// System 104) into the existing critical "Log cleared" alert (ADR-0060,
// Detections). A clear made through EasyRMM opens its own alert at once
// (jobs.raiseLogCleared); this catches every other clear, and names who made
// it from the event. An alert carries the log, the person and the time, never
// an event's other fields.
package logdetect

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strconv"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// Interval is how often the store is checked for new detections.
const Interval = time.Minute

// batch is how many detections one pass handles.
const batch = 200

// Worker opens alerts for detections.
type Worker struct {
	store *logstore.Store
	db    *database.DB
	log   *slog.Logger
	now   func() time.Time
}

// New builds a worker. A nil store makes Run and Once do nothing.
func New(store *logstore.Store, db *database.DB, log *slog.Logger) *Worker {
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	return &Worker{store: store, db: db, log: log, now: time.Now}
}

// Run checks every Interval until ctx ends.
func (w *Worker) Run(ctx context.Context) {
	if w == nil || w.store == nil {
		return
	}
	t := time.NewTicker(Interval)
	defer t.Stop()
	for {
		if err := w.Once(ctx); err != nil && ctx.Err() == nil && !errors.Is(err, logstore.ErrUnavailable) {
			w.log.Warn("log detections: a pass failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// Once handles the detections waiting, in rounds, until none is left.
func (w *Worker) Once(ctx context.Context) error {
	if w == nil || w.store == nil {
		return nil
	}
	for ctx.Err() == nil {
		list, err := w.store.PendingDetections(ctx, batch)
		if err != nil || len(list) == 0 {
			return err
		}
		ids := make([]int64, 0, len(list))
		for _, d := range list {
			if err := w.open(ctx, d); err != nil {
				return err
			}
			ids = append(ids, d.ID)
		}
		if err := w.store.MarkHandled(ctx, ids); err != nil {
			return err
		}
		if len(list) < batch {
			return nil
		}
	}
	return ctx.Err()
}

// subject is the alert's subject: the clear's own, so that a clear seen twice
// opens one alert, and different from the "clear:<run>" of a clear through
// EasyRMM.
func subject(d logstore.Detection) string {
	return "event:" + d.EventID + ":" + strconv.FormatInt(d.OccurredAt.Unix(), 10)
}

// Detail is the alert's text.
func Detail(device string, d logstore.Detection) string {
	who := d.Actor
	if who == "" {
		who = "an account the event does not name"
	}
	return fmt.Sprintf("The %s log on %s was cleared by %s at %s (event %s). The clear was made outside EasyRMM.",
		d.Log, device, who, d.OccurredAt.UTC().Format("2006-01-02 15:04 UTC"), d.EventID)
}

// open opens the alert for one detection, unless the device is gone, outside
// the dev scope, or already has the alert.
func (w *Worker) open(ctx context.Context, d logstore.Detection) error {
	if !devscope.Allowed(d.Org) {
		return nil
	}
	return w.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var name string
		err := tx.QueryRow(ctx, `SELECT name FROM devices WHERE id = $1`, d.Device).Scan(&name)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil // the computer is gone
		}
		if err != nil {
			return err
		}
		sub := subject(d)
		var have bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM alerts WHERE device_id = $1 AND kind = 'log_cleared' AND subject = $2)`, d.Device, sub).Scan(&have); err != nil || have {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
			VALUES (NULL, $1, 'Log cleared', 'log_cleared', NULL, 0, 'critical', $2, $3, left($4, 500), 0, 0, $5)`,
			d.Device, sub, d.Log, Detail(name, d), w.now().UTC())
		return err
	})
}
