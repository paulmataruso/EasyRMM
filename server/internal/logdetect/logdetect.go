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

// lockEvaluator is the advisory lock key, held in the log store, that lets one
// server run the evaluator at a time.
const lockEvaluator int64 = 6107215593023

// groupPolicyWindow is how long after EasyRMM changed a Group Policy object
// that sets audit policy the computers may apply it: the refresh interval of
// a member computer is 90 minutes with up to 30 minutes of random offset.
const groupPolicyWindow = 3 * time.Hour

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
	// full says the store's lack of room was already noticed.
	full bool
	// lead is the lock of the one server that evaluates.
	lead *database.Leader
}

// New builds a worker. A nil store makes Run and Once do nothing.
func New(store *logstore.Store, db *database.DB, log *slog.Logger) *Worker {
	if log == nil {
		log = slog.New(slog.DiscardHandler)
	}
	w := &Worker{store: store, db: db, log: log, now: time.Now}
	if store != nil {
		w.lead = store.Leader(lockEvaluator)
	}
	return w
}

// Close gives up the lock of the evaluator, if this server holds it.
func (w *Worker) Close() {
	if w != nil && w.lead != nil {
		w.lead.Close()
	}
}

// SetNotices sets where the log store's notices go. Without it none is raised.
func (w *Worker) SetNotices(n Notices) { w.notices = n }

// Run evaluates every Interval until ctx ends.
func (w *Worker) Run(ctx context.Context) {
	if w == nil || w.store == nil {
		return
	}
	defer w.Close()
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
	// One server evaluates at a time; the others do nothing until it stops.
	if ok, err := w.lead.Lead(ctx); err != nil || !ok {
		return err
	}
	if err := w.checkRollback(ctx); err != nil {
		return err
	}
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

// checkRollback compares the evaluator's position, kept in the main database
// with the alerts, with what the log store says it handled. A store that
// handled more than the position was handled by an evaluator whose alerts were
// since lost (the main database was restored from an older backup): those
// matches are evaluated again, and the alerts they open are marked replayed so
// that nobody is told again about events received before the rollback. A store
// that is another one (a new identity) starts the position over. A store
// restored from an older backup is behind the position: the position follows
// it, and the matches it holds that its backup had not yet handled are marked
// handled without being evaluated: the evaluator's position is above them, so
// they were counted into alerts that still exist, and counting them again would
// raise those alerts' counts twice. A match received after the restore has a
// number above the new position and is evaluated as usual.
func (w *Worker) checkRollback(ctx context.Context) error {
	ident, err := w.store.Identity(ctx)
	if err != nil {
		return err
	}
	handled, err := w.store.HandledHigh(ctx)
	if err != nil {
		return err
	}
	maxID, err := w.store.MaxDetection(ctx)
	if err != nil {
		return err
	}
	var replay, behind bool
	var pos int64
	err = w.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var have string
		err := tx.QueryRow(ctx, `SELECT store_identity, position FROM log_evaluator WHERE singleton FOR UPDATE`).Scan(&have, &pos)
		switch {
		case errors.Is(err, pgx.ErrNoRows), err == nil && have != ident:
			// First pass, or another store: what it handled is not in doubt.
			_, err = tx.Exec(ctx, `INSERT INTO log_evaluator (singleton, store_identity, position) VALUES (true, $1, $2)
				ON CONFLICT (singleton) DO UPDATE SET store_identity = $1, position = $2, updated_at = now()`, ident, handled)
			return err
		case err != nil:
			return err
		}
		switch {
		case handled > pos:
			replay = true
		case pos > maxID:
			behind = true
		}
		return nil
	})
	if err == nil && behind {
		// The matches first, then the position: a failure leaves the position
		// above the store, and the next pass does both again.
		if _, err = w.store.MarkHandledUpTo(ctx, maxID); err == nil {
			err = w.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
				_, err := tx.Exec(ctx, `UPDATE log_evaluator SET position = $1, updated_at = now() WHERE position > $1`, maxID)
				return err
			})
		}
	}
	if err != nil || !replay {
		return err
	}
	n, err := w.store.ReplayAbove(ctx, pos)
	if err == nil && n > 0 {
		w.log.Warn("log detections: the main database is behind the log store; evaluating the matches again", "matches", n, "position", pos)
	}
	return err
}

// advance records, with the alerts that were opened, that the matches up to
// their highest were handled.
func advance(ctx context.Context, tx pgx.Tx, ids []int64) error {
	if len(ids) == 0 {
		return nil
	}
	_, err := tx.Exec(ctx, `UPDATE log_evaluator SET position = greatest(position, $1), updated_at = now()`, slices.Max(ids))
	return err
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
	if !w.store.Ready() {
		return
	}
	// A store short of room stops taking logs for everyone (ADR-0060): the
	// computers keep their spools, and this notice says why.
	reason := w.store.Stopped(ctx)
	switch {
	case reason != "" && !w.full:
		err = w.notices.RaisePlatformNotice(ctx, NoticeIngestStopped, "log-store-space", "Collected logs are not being accepted",
			"The log store is full: "+reason+". Computers keep their logs and send them when there is room. Settings, Logs shows the disk.")
		w.full = err == nil
	case reason == "" && w.full:
		err = w.notices.ResolvePlatformNotice(ctx, NoticeIngestStopped, "log-store-space")
		w.full = err != nil
	}
	if err != nil {
		w.log.Warn("log detections: the log store space notice failed", "error", err)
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
		if err := w.db.InTx(ctx, database.System, func(tx pgx.Tx) error { return advance(ctx, tx, ids) }); err != nil {
			return err
		}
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
		if err := w.db.InTx(ctx, database.System, func(tx pgx.Tx) error { return advance(ctx, tx, causes[cause]) }); err != nil {
			return err
		}
		if err := w.store.Explain(ctx, causes[cause], cause); err != nil {
			return err
		}
	}
	handled := make([]int64, 0, len(rest))
	for _, d := range rest {
		handled = append(handled, d.ID)
	}
	if len(rest) > 0 {
		// Matches handled again after a rollback open alerts marked replayed.
		var fresh, replayed []logstore.Detection
		for _, d := range rest {
			if d.Replay {
				replayed = append(replayed, d)
			} else {
				fresh = append(fresh, d)
			}
		}
		err = w.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			for _, group := range [][]logstore.Detection{fresh, replayed} {
				if len(group) == 0 {
					continue
				}
				for _, p := range policies {
					if err := w.apply(ctx, tx, dev, name, p, group); err != nil {
						return err
					}
				}
			}
			return advance(ctx, tx, handled)
		})
		if err != nil {
			return err
		}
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
			gp, err := w.groupPolicyChange(ctx, dev, d.OccurredAt)
			if err != nil || gp {
				return "EasyRMM changed a Group Policy object that sets audit policy", err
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

// groupPolicyChange says whether EasyRMM changed a Group Policy object that
// sets audit policy in the device's organization shortly before at: the
// computer applied it when its Group Policy was next processed (ADR-0083). A
// Group Policy object changed outside EasyRMM is not known to it, and a change
// to settings other than audit policy does not explain a 4719.
func (w *Worker) groupPolicyChange(ctx context.Context, dev uuid.UUID, at time.Time) (bool, error) {
	var found bool
	err := w.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (
			SELECT 1 FROM audit_log a JOIN devices d ON d.organization_id = a.organization_id
			WHERE d.id = $1 AND a.action LIKE 'winmod.group_policy.%.change' AND a.outcome = 'success'
			  AND a.occurred_at BETWEEN $2 AND $3
			  AND (a.details->>'summary' ILIKE '%audit%' OR a.details->>'diff' ILIKE '%audit%'))`,
			dev, at.Add(-groupPolicyWindow).UTC(), at.Add(ownSlack).UTC()).Scan(&found)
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
	replay := mine[0].Replay
	if def.Mode == logdetections.PerEvent {
		for _, d := range mine {
			if err := w.openEach(ctx, tx, dev, device, p, d, replay); err != nil {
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
		return w.insert(ctx, tx, dev, p, "", "", float64(total), latest, matchDetail(def, device, total, latest), replay)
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
		latest, fmt.Sprintf("%s on %s: %d within %d minutes, %d in all; the latest at %s.", def.What, device, best, p.minutes, all, stamp(latest)), replay)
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
func (w *Worker) openEach(ctx context.Context, tx pgx.Tx, dev uuid.UUID, device string, p policy, d logstore.Detection, replay bool) error {
	sub := subject(d)
	var have bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM alerts WHERE policy_id = $1 AND device_id = $2 AND subject = $3)`, p.id, dev, sub).Scan(&have); err != nil || have {
		return err
	}
	return w.insert(ctx, tx, dev, p, sub, d.Log, 1, d.OccurredAt, Detail(device, d), replay)
}

// insert opens an alert of a log policy.
func (w *Worker) insert(ctx context.Context, tx pgx.Tx, dev uuid.UUID, p policy, subject, label string, value float64, latest time.Time, detail string, replayed bool) error {
	_, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, check_name, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at, last_match_at, replayed)
		VALUES ($1, $2, $3, 'log', $4, $5, $6, $7, $8, left($9, 300), left($10, 500), $11, $11, $12, $13, $14)`,
		p.id, dev, p.name, p.detection, p.threshold, p.minutes, p.severity, subject, label, detail, value, w.now().UTC(), latest.UTC(), replayed)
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
