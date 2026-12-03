package logstore

import (
	"context"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// eventlogProvider writes the events that say a log was cleared: Security
// 1102 and System 104 (Microsoft Learn: event 1102, and the Eventlog
// provider's 104). An event of another provider with the same number is not
// a clear.
const eventlogProvider = "Microsoft-Windows-Eventlog"

// clearEvents maps a source to the ID of its log-cleared event and the log's
// name.
var clearEvents = map[string]struct{ id, log string }{
	"windows.security": {"1102", "Security"},
	"windows.system":   {"104", "System"},
}

// Detection is a log clear seen in collected events, waiting for the
// evaluator to open its alert.
type Detection struct {
	ID         int64
	Device     uuid.UUID
	Org, Site  uuid.UUID
	Kind       string
	Source     string
	EventID    string
	Log        string
	Actor      string
	OccurredAt time.Time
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

// recordEvents saves what a stored block's events say beyond the block: a row
// for each log-cleared event, and the day's count of each event ID.
func recordEvents(ctx context.Context, tx pgx.Tx, d Device, source string, evs []logblock.Event) error {
	type key struct {
		day time.Time
		id  string
	}
	counts := map[key]int64{}
	clear, isSource := clearEvents[source]
	for _, e := range evs {
		if e.ID != "" {
			counts[key{e.Time.UTC().Truncate(24 * time.Hour), e.ID}]++
		}
		if isSource && e.ID == clear.id && e.Fields["provider"] == eventlogProvider {
			log := clear.log
			if c := e.Fields["Channel"]; c != "" {
				log = c
			}
			if _, err := tx.Exec(ctx, `INSERT INTO log_detections (device_id, organization_id, site_id, kind, source, event_id, log_name, actor, occurred_at)
				VALUES ($1, $2, $3, 'log_cleared', $4, $5, left($6, 200), left($7, 200), $8)`,
				d.ID, d.Organization, d.Site, source, e.ID, log, actorOf(e.Fields), e.Time.UTC()); err != nil {
				return err
			}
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

// PendingDetections returns up to limit detections not yet handled, oldest
// first.
func (s *Store) PendingDetections(ctx context.Context, limit int) ([]Detection, error) {
	if !s.Ready() {
		return nil, ErrUnavailable
	}
	var out []Detection
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, device_id, organization_id, site_id, kind, source, event_id, log_name, actor, occurred_at
			FROM log_detections WHERE handled_at IS NULL ORDER BY id LIMIT $1`, limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var x Detection
			if err := rows.Scan(&x.ID, &x.Device, &x.Org, &x.Site, &x.Kind, &x.Source, &x.EventID, &x.Log, &x.Actor, &x.OccurredAt); err != nil {
				return err
			}
			out = append(out, x)
		}
		return rows.Err()
	})
	return out, err
}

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
