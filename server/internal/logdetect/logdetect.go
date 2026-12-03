// Package logdetect is the detections evaluator (ADR-0060, Detections). The log
// store records each match of a detection as events arrive (logdetections);
// this worker, once a minute, takes the matches not yet handled and turns them
// into alerts of the "log" policies (ADR-0019) that cover the device:
//
//   - a match EasyRMM itself caused (a change Configure logging or a hardening
//     run made) is marked with its cause and opens no alert; the logs show it;
//   - a log cleared opens an alert for each clear, naming who cleared it;
//   - a counted detection (failed sign-ins) opens an alert once a policy's
//     threshold of matches fall within its minutes, counted by the events' own
//     times, so a late upload counts where it happened;
//   - every other detection opens one alert and counts further matches into it.
//
// An alert stays open, counting, until someone resolves it or seven days pass
// without a match (resolution "expired"): an event is not a condition that
// clears. An alert carries the detection, the device, the count and the times,
// never an event's fields, because everyone who sees the device sees its
// alerts and notifications leave EasyRMM. A log-cleared alert also names who
// cleared the log, as it always has (ADR-0068).
//
// The alert's opening is the alerts journal's, so notification rules
// (ADR-0053) see it like any other alert.
package logdetect

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"slices"
	"strconv"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/logdetections"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// Interval is how often the store is checked for new matches.
const Interval = time.Minute

// batch is how many matches one round handles.
const batch = 200

// Expiry is how long an alert of a log policy stays open without a match.
const Expiry = 7 * 24 * time.Hour

// ownSlack is how far an event's time may be from a change EasyRMM reported or
// a run it made, for the event to be that change's.
const ownSlack = 3 * time.Minute

// NoticeIngestStopped is the platform notice that the log store is not
// answering: collected logs wait on the computers (ADR-0060). It resolves when
// the store is back.
const NoticeIngestStopped = "logs_ingest_stopped"

// Notices raises and resolves notices about the platform itself.
type Notices interface {
	RaisePlatformNotice(ctx context.Context, kind, subject, title, detail string) error
	ResolvePlatformNotice(ctx context.Context, kind, subject string) error
}

// Worker evaluates detections.
type Worker struct {
	store   *logstore.Store
	db      *database.DB
	log     *slog.Logger
	notices Notices
	now     func() time.Time
	// down says the store's absence was already noticed.
	down bool
}

// New builds a worker. A nil store makes Run and Once do nothing.
func New(store *logstore.Store, db *database.DB, log *slog.Logger) *Worker {
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	return &Worker{store: store, db: db, log: log, now: time.Now}
}

// SetNotices sets where the log store's notices go. Without it none is raised.
func (w *Worker) SetNotices(n Notices) { w.notices = n }

// Run evaluates every Interval until ctx ends.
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

// Once expires old alerts and handles the matches waiting, in rounds, until
// none is left.
func (w *Worker) Once(ctx context.Context) error {
	if w == nil || w.store == nil {
		return nil
	}
	w.watchStore(ctx)
	if err := w.expire(ctx); err != nil {
		return err
	}
	for ctx.Err() == nil {
		list, err := w.store.PendingDetections(ctx, batch)
		if err != nil || len(list) == 0 {
			return err
		}
		var order []uuid.UUID
		byDevice := map[uuid.UUID][]logstore.Detection{}
		for _, d := range list {
			if _, seen := byDevice[d.Device]; !seen {
				order = append(order, d.Device)
			}
			byDevice[d.Device] = append(byDevice[d.Device], d)
		}
		for _, dev := range order {
			if err := w.device(ctx, dev, byDevice[dev]); err != nil {
				return err
			}
		}
		if len(list) < batch {
			return nil
		}
	}
	return ctx.Err()
}

// watchStore raises a notice while the log store does not answer and resolves
// it when it does.
func (w *Worker) watchStore(ctx context.Context) {
	if w.notices == nil {
		return
	}
	var err error
	switch ready := w.store.Ready(); {
	case !ready && !w.down:
		err = w.notices.RaisePlatformNotice(ctx, NoticeIngestStopped, "log-store", "Collected logs are not being stored",
			"The log store is not answering. Computers keep their logs and send them when it is back. The rest of EasyRMM works.")
		w.down = err == nil
	case ready && w.down:
		err = w.notices.ResolvePlatformNotice(ctx, NoticeIngestStopped, "log-store")
		w.down = err != nil
	}
	if err != nil {
		w.log.Warn("log detections: the log store notice failed", "error", err)
	}
}

// policy is a log policy that covers a device.
type policy struct {
	id        uuid.UUID
	name      string
	detection string
	threshold *int
	minutes   int
	severity  string
}

// device handles one device's matches.
func (w *Worker) device(ctx context.Context, dev uuid.UUID, dets []logstore.Detection) error {
	var name string
	var org uuid.UUID
	var policies []policy
	var gone bool
	err := w.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var site uuid.UUID
		err := tx.QueryRow(ctx, `SELECT name, organization_id, site_id FROM devices WHERE id = $1`, dev).Scan(&name, &org, &site)
		if errors.Is(err, pgx.ErrNoRows) {
			gone = true
			return nil
		}
		if err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT id, name, check_name, threshold, minutes, severity FROM alert_policies
			WHERE kind = 'log' AND enabled AND (organization_id IS NULL OR (organization_id = $1 AND (site_id IS NULL OR site_id = $2)))
			ORDER BY lower(name), id`, org, site)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var p policy
			if err := rows.Scan(&p.id, &p.name, &p.detection, &p.threshold, &p.minutes, &p.severity); err != nil {
				return err
			}
			policies = append(policies, p)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	ids := make([]int64, 0, len(dets))
	for _, d := range dets {
		ids = append(ids, d.ID)
	}
	if gone || !devscope.Allowed(org) {
		return w.store.MarkHandled(ctx, ids)
	}

	// What EasyRMM caused is explained, not alerted.
	causes := map[string][]int64{}
	var rest []logstore.Detection
	for _, d := range dets {
		cause, err := w.explain(ctx, dev, d)
		if err != nil {
			return err
		}
		if cause == "" {
			rest = append(rest, d)
			continue
		}
		causes[cause] = append(causes[cause], d.ID)
	}
	for _, cause := range slices.Sorted(maps.Keys(causes)) {
		if err := w.store.Explain(ctx, causes[cause], cause); err != nil {
			return err
		}
	}
	if len(rest) > 0 {
		err = w.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			for _, p := range policies {
				if err := w.apply(ctx, tx, dev, name, p, rest); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	handled := make([]int64, 0, len(rest))
	for _, d := range rest {
		handled = append(handled, d.ID)
	}
	return w.store.MarkHandled(ctx, handled)
}

// explain says why EasyRMM caused a match, or returns "" when someone else did
// (or nobody knows).
func (w *Worker) explain(ctx context.Context, dev uuid.UUID, d logstore.Detection) (string, error) {
	switch d.Kind {
	case logdetections.AuditPolicyChanged:
		if d.Source == "windows.security" {
			own, err := w.store.OwnChange(ctx, dev, agentproto.ChangeAuditPolicy, d.OccurredAt, ownSlack)
			if err != nil || own {
				return "Configure logging changed the audit policy", err
			}
			return "", nil
		}
		own, err := w.store.OwnChange(ctx, dev, agentproto.ChangeAuditRules, d.OccurredAt, ownSlack)
		if err != nil || own {
			return "Configure logging loaded its audit rules", err
		}
		run, err := w.hardeningRun(ctx, dev, "audit", false, d.OccurredAt)
		if err != nil || run {
			return "A hardening run changed the audit rules", err
		}
	case logdetections.ProtectionOff:
		run, err := w.hardeningRun(ctx, dev, "defender", true, d.OccurredAt)
		if err != nil || run {
			return "A hardening run changed Defender's settings", err
		}
	}
	return "", nil
}

// hardeningRun says whether a hardening job that applies or undoes the module
// ran on the device around at (ADR-0054): from a little before it started to a
// little after it finished.
func (w *Worker) hardeningRun(ctx context.Context, dev uuid.UUID, module string, windows bool, at time.Time) (bool, error) {
	var found bool
	err := w.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (
			SELECT 1 FROM job_runs r JOIN jobs j ON j.id = r.job_id
			WHERE r.device_id = $1 AND j.kind = 'hardening' AND j.hardening->>'mode' IN ('apply', 'undo')
			  AND j.hardening->'modules' ? $2
			  AND (coalesce(j.hardening->>'platform', 'linux') = 'windows') = $3
			  AND r.started_at IS NOT NULL
			  AND $4 BETWEEN r.started_at - make_interval(secs => $5) AND coalesce(r.finished_at, r.deadline_at, now()) + make_interval(secs => $5))`,
			dev, module, windows, at.UTC(), ownSlack.Seconds()).Scan(&found)
	})
	return found, err
}

// apply turns a device's unexplained matches into the alerts of one policy.
func (w *Worker) apply(ctx context.Context, tx pgx.Tx, dev uuid.UUID, device string, p policy, dets []logstore.Detection) error {
	def, ok := logdetections.ByKey(p.detection)
	if !ok {
		return nil
	}
	var mine []logstore.Detection
	for _, d := range dets {
		if d.Kind == p.detection {
			mine = append(mine, d)
		}
	}
	if len(mine) == 0 {
		return nil
	}
	if def.Mode == logdetections.PerEvent {
		for _, d := range mine {
			if err := w.openEach(ctx, tx, dev, device, p, d); err != nil {
				return err
			}
		}
		return nil
	}
	total, first, latest, maxID := 0, mine[0].OccurredAt, mine[0].OccurredAt, int64(0)
	for _, d := range mine {
		total += d.Count
		first, latest = earlier(first, d.OccurredAt), later(latest, d.OccurredAt)
		maxID = max(maxID, d.ID)
	}
	var alert uuid.UUID
	var have float64
	err := tx.QueryRow(ctx, `SELECT id, last_value FROM alerts WHERE policy_id = $1 AND device_id = $2 AND subject = '' AND status <> 'resolved'`,
		p.id, dev).Scan(&alert, &have)
	open := err == nil
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	switch {
	case open:
		_, err = tx.Exec(ctx, `UPDATE alerts SET last_value = $2, last_match_at = greatest(coalesce(last_match_at, $3), $3), detail = left($4, 500) WHERE id = $1`,
			alert, have+float64(total), latest.UTC(), matchDetail(def, device, int(have)+total, latest))
		return err
	case def.Mode == logdetections.Sticky:
		return w.insert(ctx, tx, dev, p, "", "", float64(total), latest, matchDetail(def, device, total, latest))
	}
	// Counted: the most matches in any window of the policy's minutes, by the
	// events' own times, among what was received up to this round's last.
	if p.threshold == nil {
		return nil
	}
	window := time.Duration(p.minutes) * time.Minute
	counts, err := w.store.MatchCounts(ctx, dev, p.detection, first.Add(-window), latest, maxID)
	if err != nil {
		return err
	}
	best, all, sum, lo := 0, 0, 0, 0
	for hi, c := range counts {
		all += c.Count
		sum += c.Count
		for counts[hi].At.Sub(counts[lo].At) > window {
			sum -= counts[lo].Count
			lo++
		}
		best = max(best, sum)
	}
	if best < *p.threshold {
		return nil
	}
	return w.insert(ctx, tx, dev, p, "", "", float64(all),
		latest, fmt.Sprintf("%s on %s: %d within %d minutes, %d in all; the latest at %s.", def.What, device, best, p.minutes, all, stamp(latest)))
}

func earlier(a, b time.Time) time.Time {
	if b.Before(a) {
		return b
	}
	return a
}

func later(a, b time.Time) time.Time {
	if b.After(a) {
		return b
	}
	return a
}

func stamp(t time.Time) string { return t.UTC().Format("2006-01-02 15:04 UTC") }

// matchDetail is the text of an alert that counts matches. It names no event
// field.
func matchDetail(def logdetections.Def, device string, count int, latest time.Time) string {
	return fmt.Sprintf("%s on %s: %d times; the latest at %s.", def.What, device, count, stamp(latest))
}

// subject is a log-cleared alert's subject: the clear's own, so that a clear
// seen twice opens one alert, and different from the "clear:<run>" of a clear
// through EasyRMM.
func subject(d logstore.Detection) string {
	return "event:" + d.EventID + ":" + strconv.FormatInt(d.OccurredAt.Unix(), 10)
}

// Detail is a log-cleared alert's text.
func Detail(device string, d logstore.Detection) string {
	who := d.Actor
	if who == "" {
		who = "an account the event does not name"
	}
	return fmt.Sprintf("The %s log on %s was cleared by %s at %s (event %s). The clear was made outside EasyRMM.",
		d.Log, device, who, stamp(d.OccurredAt), d.EventID)
}

// openEach opens the alert for one log clear, unless the device already has it.
func (w *Worker) openEach(ctx context.Context, tx pgx.Tx, dev uuid.UUID, device string, p policy, d logstore.Detection) error {
	sub := subject(d)
	var have bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM alerts WHERE policy_id = $1 AND device_id = $2 AND subject = $3)`, p.id, dev, sub).Scan(&have); err != nil || have {
		return err
	}
	return w.insert(ctx, tx, dev, p, sub, d.Log, 1, d.OccurredAt, Detail(device, d))
}

// insert opens an alert of a log policy.
func (w *Worker) insert(ctx context.Context, tx pgx.Tx, dev uuid.UUID, p policy, subject, label string, value float64, latest time.Time, detail string) error {
	_, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, check_name, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at, last_match_at)
		VALUES ($1, $2, $3, 'log', $4, $5, $6, $7, $8, left($9, 300), left($10, 500), $11, $11, $12, $13)`,
		p.id, dev, p.name, p.detection, p.threshold, p.minutes, p.severity, subject, label, detail, value, w.now().UTC(), latest.UTC())
	return err
}

// expire resolves the alerts of log policies with no match for Expiry.
func (w *Worker) expire(ctx context.Context) error {
	return w.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE alerts SET status = 'resolved', resolved_at = $1, resolution = 'expired'
			WHERE kind = 'log' AND status <> 'resolved' AND coalesce(last_match_at, opened_at) < $2`,
			w.now().UTC(), w.now().Add(-Expiry).UTC())
		return err
	})
}
