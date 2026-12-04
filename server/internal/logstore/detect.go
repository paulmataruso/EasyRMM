package logstore

import (
	"context"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logdetections"
)

// Detection is a match of a detection (logdetections) in collected events,
// waiting for the evaluator.
type Detection struct {
	ID        int64
	Device    uuid.UUID
	Org, Site uuid.UUID
	// Kind is the detection's key.
	Kind    string
	Source  string
	EventID string
	// Log and Actor name the log cleared and who cleared it, for a
	// log-cleared match only.
	Log   string
	Actor string
	// Count is how many events the row stands for; OccurredAt the time of
	// the first.
	Count      int
	OccurredAt time.Time
	// Replay says the evaluator handled this match before, and the alerts it
	// opened were lost in a rollback: its alerts are marked replayed.
	Replay bool
}

// actorOf names who cleared the log from the event: DOMAIN\name, or the name
// alone.
func actorOf(f map[string]string) string {
	name := strings.TrimSpace(f["SubjectUserName"])
	if name == "" {
		return ""
	}
	if dom := strings.TrimSpace(f["SubjectDomainName"]); dom != "" {
		return dom + `\` + name
	}
	return name
}

// clearedLog names the log a log-cleared event says was cleared: the event's
// own channel (104 names the one cleared), else the source's.
func clearedLog(source string, e logblock.Event) string {
	if c := e.Fields["Channel"]; c != "" {
		return c
	}
	if source == "windows.system" {
		return "System"
	}
	return "Security"
}

// recordEvents saves what a stored block's events say beyond the block: the
// matches of the detections, and the day's count of each event ID. A
// detection that alerts for each event gets a row for each; the others a row
// for each minute, with a count, so that a storm of matches stays small.
func recordEvents(ctx context.Context, tx pgx.Tx, d Device, source string, evs []logblock.Event) error {
	type key struct {
		day time.Time
		id  string
	}
	type group struct {
		kind, id string
		minute   time.Time
	}
	type first struct {
		at    time.Time
		count int
	}
	counts := map[key]int64{}
	groups := map[group]*first{}
	for _, e := range evs {
		if e.ID != "" {
			counts[key{e.Time.UTC().Truncate(24 * time.Hour), e.ID}]++
		}
		for _, kind := range logdetections.Matches(source, e) {
			if def, _ := logdetections.ByKey(kind); def.Mode == logdetections.PerEvent {
				log := ""
				if kind == logdetections.LogCleared {
					log = clearedLog(source, e)
				}
				if _, err := tx.Exec(ctx, `INSERT INTO log_detections (device_id, organization_id, site_id, kind, source, event_id, log_name, actor, occurred_at)
					VALUES ($1, $2, $3, $4, $5, $6, left($7, 200), left($8, 200), $9)`,
					d.ID, d.Organization, d.Site, kind, source, e.ID, log, actorOf(e.Fields), e.Time.UTC()); err != nil {
					return err
				}
				continue
			}
			g := group{kind, e.ID, e.Time.UTC().Truncate(time.Minute)}
			if f := groups[g]; f != nil {
				f.count++
				if e.Time.Before(f.at) {
					f.at = e.Time.UTC()
				}
			} else {
				groups[g] = &first{at: e.Time.UTC(), count: 1}
			}
		}
	}
	gkeys := make([]group, 0, len(groups))
	for g := range groups {
		gkeys = append(gkeys, g)
	}
	sort.Slice(gkeys, func(i, j int) bool {
		a, b := gkeys[i], gkeys[j]
		if !a.minute.Equal(b.minute) {
			return a.minute.Before(b.minute)
		}
		if a.kind != b.kind {
			return a.kind < b.kind
		}
		return a.id < b.id
	})
	for _, g := range gkeys {
		f := groups[g]
		if _, err := tx.Exec(ctx, `INSERT INTO log_detections (device_id, organization_id, site_id, kind, source, event_id, occurred_at, count)
			VALUES ($1, $2, $3, $4, $5, left($6, 20), $7, $8)`,
			d.ID, d.Organization, d.Site, g.kind, source, g.id, f.at, f.count); err != nil {
			return err
		}
	}
	keys := make([]key, 0, len(counts))
	for k := range counts {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		if !keys[i].day.Equal(keys[j].day) {
			return keys[i].day.Before(keys[j].day)
		}
		return keys[i].id < keys[j].id
	})
	for _, k := range keys {
		if _, err := tx.Exec(ctx, `INSERT INTO log_daily_ids (device_id, organization_id, site_id, day, source, event_id, events)
			VALUES ($1, $2, $3, $4, $5, left($6, 20), $7)
			ON CONFLICT (device_id, day, source, event_id) DO UPDATE SET events = log_daily_ids.events + excluded.events`,
			d.ID, d.Organization, d.Site, k.day, source, k.id, counts[k]); err != nil {
			return err
		}
	}
	return nil
}

// ownChangeKinds are the kinds of change the agent may report.
var ownChangeKinds = map[string]bool{agentproto.ChangeAuditPolicy: true, agentproto.ChangeAuditRules: true}

// recordChanges saves the changes Configure logging says it made. A change
// from the future, older than two days, or of a kind not known is left out:
// the evaluator only compares them with events of a day or so.
func recordChanges(ctx context.Context, tx pgx.Tx, d Device, changes []agentproto.CollectedChange, now time.Time) error {
	for _, c := range changes {
		if !ownChangeKinds[c.Kind] || c.Time.After(now.Add(MaxClockSkew)) || c.Time.Before(now.Add(-48*time.Hour)) {
			continue
		}
		if _, err := tx.Exec(ctx, `INSERT INTO log_own_changes (device_id, organization_id, site_id, kind, occurred_at, detail)
			VALUES ($1, $2, $3, $4, $5, left($6, 300))`, d.ID, d.Organization, d.Site, c.Kind, c.Time.UTC(), c.Detail); err != nil {
			return err
		}
	}
	return nil
}

// OwnChange says whether the agent reported a change of the kind within slack
// of at: Configure logging made it, and what changed because of it is not
// someone else's doing.
func (s *Store) OwnChange(ctx context.Context, device uuid.UUID, kind string, at time.Time, slack time.Duration) (bool, error) {
	if !s.Ready() {
		return false, ErrUnavailable
	}
	var found bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM log_own_changes WHERE device_id = $1 AND kind = $2
			AND occurred_at BETWEEN $3 AND $4)`, device, kind, at.Add(-slack), at.Add(slack)).Scan(&found)
	})
	return found, err
}

// PendingDetections returns up to limit detections not yet handled, oldest
// first.
func (s *Store) PendingDetections(ctx context.Context, limit int) ([]Detection, error) {
	if !s.Ready() {
		return nil, ErrUnavailable
	}
	var out []Detection
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, device_id, organization_id, site_id, kind, source, event_id, log_name, actor, count, occurred_at, replay
			FROM log_detections WHERE handled_at IS NULL ORDER BY id LIMIT $1`, limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var x Detection
			if err := rows.Scan(&x.ID, &x.Device, &x.Org, &x.Site, &x.Kind, &x.Source, &x.EventID, &x.Log, &x.Actor, &x.Count, &x.OccurredAt, &x.Replay); err != nil {
				return err
			}
			out = append(out, x)
		}
		return rows.Err()
	})
	return out, err
}

// HandledHigh is the highest ID of a detection the evaluator has handled, or 0.
func (s *Store) HandledHigh(ctx context.Context) (int64, error) {
	if !s.Ready() {
		return 0, ErrUnavailable
	}
	var high int64
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT coalesce(max(id), 0) FROM log_detections WHERE handled_at IS NOT NULL`).Scan(&high)
	})
	return high, err
}

// MaxDetection is the highest ID of any detection, or 0: the store's own
// position, which a store restored from a backup has behind the evaluator's.
func (s *Store) MaxDetection(ctx context.Context) (int64, error) {
	if !s.Ready() {
		return 0, ErrUnavailable
	}
	var high int64
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT coalesce(max(id), 0) FROM log_detections`).Scan(&high)
	})
	return high, err
}

// ReplayAbove has every detection handled above id evaluated again, marked as
// a replay, and says how many.
func (s *Store) ReplayAbove(ctx context.Context, id int64) (int64, error) {
	if !s.Ready() {
		return 0, ErrUnavailable
	}
	var n int64
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE log_detections SET handled_at = NULL, explained = '', replay = true
			WHERE id > $1 AND handled_at IS NOT NULL`, id)
		n = tag.RowsAffected()
		return err
	})
	return n, err
}

// MarkHandledUpTo marks every detection at or below id handled. A store
// restored from an older backup holds matches the main database already counted
// into alerts (its position is above them) but the backup had not yet handled:
// they are not counted again.
func (s *Store) MarkHandledUpTo(ctx context.Context, id int64) (int64, error) {
	if !s.Ready() {
		return 0, ErrUnavailable
	}
	var n int64
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE log_detections SET handled_at = now(), explained = '' WHERE id <= $1 AND handled_at IS NULL`, id)
		n = tag.RowsAffected()
		return err
	})
	return n, err
}

// Leader is the advisory lock that lets one server run the evaluator at a
// time, held in the store.
func (s *Store) Leader(key int64) *database.Leader { return s.db.Leader(key) }

// MarkHandled marks detections handled once their alerts are open.
func (s *Store) MarkHandled(ctx context.Context, ids []int64) error {
	if len(ids) == 0 {
		return nil
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE log_detections SET handled_at = now() WHERE id = ANY($1) AND handled_at IS NULL`, ids)
		return err
	})
}

// Explain marks detections handled because EasyRMM caused them: they open no
// alert, and the logs show the cause.
func (s *Store) Explain(ctx context.Context, ids []int64, cause string) error {
	if len(ids) == 0 {
		return nil
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE log_detections SET handled_at = now(), explained = left($2, 200) WHERE id = ANY($1) AND handled_at IS NULL`, ids, cause)
		return err
	})
}

// MatchCount is how many events of a detection a device logged at a time.
type MatchCount struct {
	At    time.Time
	Count int
}

// MatchCounts returns the unexplained matches of one detection on a device
// between since and until, by the events' own times, oldest first, of the rows up to ID upto: what a
// counted detection's window is measured on, late uploads included.
func (s *Store) MatchCounts(ctx context.Context, device uuid.UUID, kind string, since, until time.Time, upto int64) ([]MatchCount, error) {
	if !s.Ready() {
		return nil, ErrUnavailable
	}
	var out []MatchCount
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT occurred_at, count FROM log_detections
			WHERE device_id = $1 AND kind = $2 AND explained = '' AND occurred_at BETWEEN $3 AND $4 AND id <= $5
			ORDER BY occurred_at LIMIT 100000`, device, kind, since.UTC(), until.UTC(), upto)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var c MatchCount
			if err := rows.Scan(&c.At, &c.Count); err != nil {
				return err
			}
			out = append(out, c)
		}
		return rows.Err()
	})
	return out, err
}

// causes returns, for a device and a range, the matches EasyRMM explained, by
// source, code and minute, so that the logs can show each event's cause.
func causes(ctx context.Context, tx pgx.Tx, devices []uuid.UUID, since, until time.Time) (map[causeKey]string, error) {
	rows, err := tx.Query(ctx, `SELECT device_id, source, event_id, date_trunc('minute', occurred_at), explained FROM log_detections
		WHERE device_id = ANY($1) AND explained <> '' AND occurred_at BETWEEN $2 AND $3`, devices, since.UTC(), until.UTC())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[causeKey]string{}
	for rows.Next() {
		var k causeKey
		var cause string
		var minute time.Time
		if err := rows.Scan(&k.device, &k.source, &k.id, &minute, &cause); err != nil {
			return nil, err
		}
		k.minute = minute.Unix()
		out[k] = cause
	}
	return out, rows.Err()
}

// causeKey finds an explained match among a device's events.
type causeKey struct {
	device     uuid.UUID
	source, id string
	minute     int64 // Unix seconds
}

// DayCount is how many events of one ID a device logged on a day.
type DayCount struct {
	Day     time.Time `json:"day"`
	Source  string    `json:"source"`
	EventID string    `json:"id"`
	Events  int64     `json:"events"`
}

// DailyCounts returns what a device logged by day and event ID between since
// and until, in the caller's scope; ids limits to these event IDs, none is
// all.
func (s *Store) DailyCounts(ctx context.Context, scope database.Scope, device uuid.UUID, since, until time.Time, ids []string) ([]DayCount, error) {
	if !s.Ready() {
		return nil, ErrUnavailable
	}
	out := []DayCount{}
	err := s.db.ReadTx(ctx, scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT day, source, event_id, events FROM log_daily_ids
			WHERE device_id = $1 AND day >= $2::timestamptz::date AND day <= $3::timestamptz::date AND (cardinality($4::text[]) = 0 OR event_id = ANY($4))
			ORDER BY day, source, event_id LIMIT 5000`, device, since.UTC(), until.UTC(), ids)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var c DayCount
			if err := rows.Scan(&c.Day, &c.Source, &c.EventID, &c.Events); err != nil {
				return err
			}
			out = append(out, c)
		}
		return rows.Err()
	})
	return out, err
}
