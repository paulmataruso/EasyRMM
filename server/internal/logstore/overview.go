package logstore

import (
	"context"
	"fmt"
	"sort"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Charts and diagnostic views (ADR-0060 amendment). Every number here comes
// from the hourly facts and the blocks' own summaries, never from opening a
// block, so an overview of a year of a large fleet is a few indexed queries.

// OverviewQuery selects what an overview covers: the same scope and source
// filters as a search.
type OverviewQuery struct {
	Since, Until time.Time
	Orgs, Sites  []uuid.UUID
	Devices      []uuid.UUID
	Sources      []string
	OS           string
	Apps         []string
	Levels       []string
	// Facets asks only for the sources and applications that have logs: what
	// the console's filters offer.
	Facets bool
}

// Overview limits.
const (
	topDevices = 25
	topCodes   = 15
	// codesSpan is the longest range the top codes are counted over: they are
	// read from the blocks' summaries, which a longer range multiplies.
	codesSpan = 14 * 24 * time.Hour
)

// Point is the events of one bucket and level.
type Point struct {
	Time   time.Time `json:"time"`
	Level  string    `json:"level"`
	Events int64     `json:"events"`
}

// SourceCount is what a source logged.
type SourceCount struct {
	Source  string `json:"source"`
	OS      string `json:"os,omitempty"`
	App     string `json:"app,omitempty"`
	Events  int64  `json:"events"`
	Bytes   int64  `json:"bytes"`
	Errors  int64  `json:"errors"`
	Devices int64  `json:"devices"`
}

// AppCount is what an application logged, over all of its sources.
type AppCount struct {
	App     string   `json:"app"`
	OS      []string `json:"os"`
	Sources []string `json:"sources"`
	Events  int64    `json:"events"`
	Errors  int64    `json:"errors"`
	Warns   int64    `json:"warnings"`
	// Devices is the most devices any one of its sources came from.
	Devices int64 `json:"devices"`
}

// DeviceCount is what a device logged.
type DeviceCount struct {
	Device uuid.UUID `json:"deviceId"`
	Name   string    `json:"name,omitempty"`
	Events int64     `json:"events"`
	Errors int64     `json:"errors"`
	Warns  int64     `json:"warnings"`
}

// CodeCount is how often an event code was logged.
type CodeCount struct {
	Code   string `json:"code"`
	Events int64  `json:"events"`
}

// Overview is the answer.
type Overview struct {
	Since   time.Time        `json:"since"`
	Until   time.Time        `json:"until"`
	Bucket  string           `json:"bucket"` // "hour" or "day"
	Total   int64            `json:"total"`
	Bytes   int64            `json:"bytes"`
	Series  []Point          `json:"series"`
	Levels  map[string]int64 `json:"levels"`
	Sources []SourceCount    `json:"sources"`
	Apps    []AppCount       `json:"apps"`
	Devices []DeviceCount    `json:"devices"`
	Codes   []CodeCount      `json:"codes"`
	// CodesSkipped says the range was too long for the top codes.
	CodesSkipped bool `json:"codesSkipped,omitempty"`
}

func (q *OverviewQuery) normalise(now time.Time) error {
	if q.Until.IsZero() {
		q.Until = now
	}
	if q.Since.IsZero() {
		q.Since = q.Until.Add(-DefaultRange)
	}
	switch {
	case !q.Since.Before(q.Until):
		return apperr.Invalid("since", "must be before until")
	case q.Until.Sub(q.Since) > 400*24*time.Hour:
		return apperr.Invalid("since", "the range is longer than a year")
	}
	f := FleetQuery{Since: q.Since, Until: q.Until, Orgs: q.Orgs, Sites: q.Sites, Devices: q.Devices, Sources: q.Sources, OS: q.OS, Apps: q.Apps, Levels: q.Levels}
	if err := f.Normalise(now); err != nil {
		return err
	}
	return nil
}

// Overview returns the charts for the sites the caller may read.
func (s *Service) Overview(ctx context.Context, c access.Caller, q OverviewQuery) (*Overview, error) {
	if !s.Available() {
		return nil, ErrUnavailable
	}
	if !c.CanAnywhere(rbac.PermLogView) {
		return nil, apperr.Forbidden()
	}
	if err := q.normalise(s.store.now()); err != nil {
		return nil, err
	}
	reach, _, err := s.reach(ctx, c)
	if err != nil {
		return nil, err
	}
	o, err := s.store.overview(ctx, c, reach, q)
	if err != nil {
		return nil, err
	}
	if len(o.Devices) > 0 {
		evs := make([]FleetEvent, len(o.Devices))
		for i, d := range o.Devices {
			evs[i].Device = d.Device
		}
		names, err := s.names(ctx, c, evs)
		if err != nil {
			return nil, err
		}
		for i := range o.Devices {
			o.Devices[i].Name = names[o.Devices[i].Device].device
		}
	}
	return o, nil
}

func (s *Store) overview(ctx context.Context, c access.Caller, reach Reach, q OverviewQuery) (*Overview, error) {
	o := &Overview{Since: q.Since, Until: q.Until, Bucket: "hour", Series: []Point{}, Levels: map[string]int64{},
		Sources: []SourceCount{}, Apps: []AppCount{}, Devices: []DeviceCount{}, Codes: []CodeCount{}}
	if q.Until.Sub(q.Since) > 72*time.Hour {
		o.Bucket = "day"
	}
	if len(reach.Sites) == 0 {
		return o, nil
	}
	where := `site_id = ANY ($1) AND hour >= $2 AND hour < $3`
	args := []any{reach.Sites, q.Since.Truncate(time.Hour), q.Until}
	add := func(cond string, v any) {
		args = append(args, v)
		where += fmt.Sprintf(" AND %s ($%d)", cond, len(args))
	}
	if len(q.Orgs) > 0 {
		add("organization_id = ANY", q.Orgs)
	}
	if len(q.Sites) > 0 {
		add("site_id = ANY", q.Sites)
	}
	if len(q.Devices) > 0 {
		add("device_id = ANY", q.Devices)
	}
	if len(q.Sources) > 0 {
		add("source = ANY", q.Sources)
	}
	if q.OS != "" {
		add("source LIKE", q.OS+".%")
	}
	if len(q.Apps) > 0 {
		add("source ~", appPattern(q.Apps))
	}
	if len(q.Levels) > 0 {
		add("level = ANY", q.Levels)
	}
	apps := map[string]*AppCount{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		// By source: the facets, the sources' table and the applications.
		rows, err := tx.Query(ctx, `SELECT source, sum(events)::bigint, sum(bytes)::bigint,
				coalesce(sum(events) FILTER (WHERE level = 'error'), 0)::bigint,
				coalesce(sum(events) FILTER (WHERE level = 'warn'), 0)::bigint, count(DISTINCT device_id)::bigint
			FROM log_hourly_facts WHERE `+where+` GROUP BY source ORDER BY 2 DESC`, args...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var sc SourceCount
			var warns int64
			if err := rows.Scan(&sc.Source, &sc.Events, &sc.Bytes, &sc.Errors, &warns, &sc.Devices); err != nil {
				return err
			}
			sc.OS, sc.App = SourceOS(sc.Source), SourceApp(sc.Source)
			o.Total += sc.Events
			o.Bytes += sc.Bytes
			o.Sources = append(o.Sources, sc)
			if sc.App != "" {
				a := apps[sc.App]
				if a == nil {
					a = &AppCount{App: sc.App, OS: []string{}, Sources: []string{}}
					apps[sc.App] = a
				}
				a.Events += sc.Events
				a.Errors += sc.Errors
				a.Warns += warns
				a.Devices = max(a.Devices, sc.Devices)
				a.Sources = append(a.Sources, sc.Source)
				if sc.OS != "" && !contains(a.OS, sc.OS) {
					a.OS = append(a.OS, sc.OS)
				}
			}
		}
		if err := rows.Err(); err != nil {
			return err
		}
		if q.Facets {
			return nil
		}
		// By time and level.
		prows, err := tx.Query(ctx, `SELECT date_trunc('`+o.Bucket+`', hour AT TIME ZONE 'UTC') AT TIME ZONE 'UTC', level, sum(events)::bigint
			FROM log_hourly_facts WHERE `+where+` GROUP BY 1, 2 ORDER BY 1, 2`, args...)
		if err != nil {
			return err
		}
		defer prows.Close()
		for prows.Next() {
			var p Point
			if err := prows.Scan(&p.Time, &p.Level, &p.Events); err != nil {
				return err
			}
			o.Series = append(o.Series, p)
			o.Levels[p.Level] += p.Events
		}
		if err := prows.Err(); err != nil {
			return err
		}
		// The busiest devices.
		drows, err := tx.Query(ctx, `SELECT device_id, sum(events)::bigint,
				coalesce(sum(events) FILTER (WHERE level = 'error'), 0)::bigint,
				coalesce(sum(events) FILTER (WHERE level = 'warn'), 0)::bigint
			FROM log_hourly_facts WHERE `+where+fmt.Sprintf(` GROUP BY device_id ORDER BY 2 DESC LIMIT %d`, topDevices), args...)
		if err != nil {
			return err
		}
		defer drows.Close()
		for drows.Next() {
			var d DeviceCount
			if err := drows.Scan(&d.Device, &d.Events, &d.Errors, &d.Warns); err != nil {
				return err
			}
			o.Devices = append(o.Devices, d)
		}
		if err := drows.Err(); err != nil {
			return err
		}
		// The commonest event codes, from the blocks' summaries.
		if q.Until.Sub(q.Since) > codesSpan {
			o.CodesSkipped = true
			return nil
		}
		cwhere, cargs := blockWhere(reach, q)
		crows, err := tx.Query(ctx, `SELECT k, sum(v::bigint)::bigint FROM log_blocks, jsonb_each_text(facts->'ids') AS j(k, v)
			WHERE `+cwhere+fmt.Sprintf(` GROUP BY k ORDER BY 2 DESC LIMIT %d`, topCodes), cargs...)
		if err != nil {
			return err
		}
		defer crows.Close()
		for crows.Next() {
			var cc CodeCount
			if err := crows.Scan(&cc.Code, &cc.Events); err != nil {
				return err
			}
			o.Codes = append(o.Codes, cc)
		}
		return crows.Err()
	})
	if err != nil {
		return nil, fmt.Errorf("logstore: reading the overview: %w", s.unavailable(ctx, err))
	}
	for _, a := range apps {
		sort.Strings(a.OS)
		sort.Strings(a.Sources)
		o.Apps = append(o.Apps, *a)
	}
	sort.Slice(o.Apps, func(i, j int) bool {
		if o.Apps[i].Events != o.Apps[j].Events {
			return o.Apps[i].Events > o.Apps[j].Events
		}
		return o.Apps[i].App < o.Apps[j].App
	})
	return o, nil
}

// blockWhere is the condition on blocks for the same scope: blocks whose time
// overlaps the range, of the sites in reach. Levels are not a block's.
func blockWhere(reach Reach, q OverviewQuery) (string, []any) {
	where := `site_id = ANY ($1) AND retention_class <> 'forward' AND end_time >= $2 AND start_time <= $3 AND start_time >= $4`
	args := []any{reach.Sites, q.Since, q.Until, q.Since.Add(-maxSpan)}
	add := func(cond string, v any) {
		args = append(args, v)
		where += fmt.Sprintf(" AND %s ($%d)", cond, len(args))
	}
	if len(q.Orgs) > 0 {
		add("organization_id = ANY", q.Orgs)
	}
	if len(q.Sites) > 0 {
		add("site_id = ANY", q.Sites)
	}
	if len(q.Devices) > 0 {
		add("device_id = ANY", q.Devices)
	}
	if len(q.Sources) > 0 {
		add("source = ANY", q.Sources)
	}
	if q.OS != "" {
		add("source LIKE", q.OS+".%")
	}
	if len(q.Apps) > 0 {
		add("source ~", appPattern(q.Apps))
	}
	return where, args
}
