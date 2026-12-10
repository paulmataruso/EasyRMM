package logstore

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Limits of a search over many devices.
const (
	// DefaultFleetLimit is how many matching events a search keeps when it
	// is not told; MaxFleetLimit the most (an export's).
	DefaultFleetLimit = 2000
	MaxFleetLimit     = 100000
	// MaxFleetBlocks is the most blocks one search opens; a search that
	// would need more says it stopped, and how far back it got.
	MaxFleetBlocks = 20000
	// fleetPage is how many blocks are read and opened at a time.
	fleetPage = 32
)

// FleetQuery selects events across devices (ADR-0060, Searching and viewing).
// Facts choose the blocks (device, site, source and time); everything else is
// tested on the events. The field filters match, in any case, a part of any
// of the fields a kind of event keeps that name the thing: user, address,
// process, file hash, service or task.
type FleetQuery struct {
	Since   time.Time   `json:"since"`
	Until   time.Time   `json:"until"`
	Orgs    []uuid.UUID `json:"organizations,omitempty"`
	Sites   []uuid.UUID `json:"sites,omitempty"`
	Devices []uuid.UUID `json:"devices,omitempty"`
	Sources []string    `json:"sources,omitempty"`
	// OS is "windows" or "linux"; Apps are applications such as nginx or
	// iis (see SourceApp). Both narrow the sources.
	OS        string   `json:"os,omitempty"`
	Apps      []string `json:"apps,omitempty"`
	Codes     []string `json:"codes,omitempty"`
	Levels    []string `json:"levels,omitempty"`
	User      string   `json:"user,omitempty"`
	Address   string   `json:"address,omitempty"`
	Process   string   `json:"process,omitempty"`
	Hash      string   `json:"hash,omitempty"`
	Service   string   `json:"service,omitempty"`
	Text      string   `json:"q,omitempty"`
	Limit     int      `json:"limit,omitempty"`
	codeSet   map[string]bool
	levelSet  map[string]bool
	needles   []fieldNeedle
	textNeedl string
}

// fieldNames are the fields each field filter looks in, by name, in any case.
var fieldNames = map[string][]string{
	"user":    {"TargetUserName", "SubjectUserName", "UserName", "User", "acct", "user", "TargetUser", "AccountName"},
	"address": {"IpAddress", "SourceNetworkAddress", "SourceAddress", "DestinationIp", "SourceIp", "addr", "ClientAddress", "hostname"},
	"process": {"NewProcessName", "ProcessName", "Image", "ParentImage", "ParentProcessName", "exe", "comm"},
	"hash":    {"Hashes", "Hash", "SHA256", "MD5", "SHA1"},
	"service": {"ServiceName", "TaskName", "unit", "identifier"},
}

type fieldNeedle struct {
	names  map[string]bool // lower-case
	needle string          // lower-case
}

// Normalise checks a query and fills in its defaults.
func (q *FleetQuery) Normalise(now time.Time) error {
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
	switch {
	case q.Limit == 0:
		q.Limit = DefaultFleetLimit
	case q.Limit < 0 || q.Limit > MaxFleetLimit:
		return apperr.Invalid("limit", fmt.Sprintf("must be between 1 and %d", MaxFleetLimit))
	}
	if len(q.Orgs) > 50 || len(q.Sites) > 200 || len(q.Devices) > 200 || len(q.Sources) > 20 || len(q.Codes) > 50 || len(q.Levels) > 4 {
		return apperr.Invalid("organizations", "too many values in a filter")
	}
	for _, src := range q.Sources {
		if !sourceRE.MatchString(src) {
			return apperr.Invalid("sources", "is not a source name")
		}
	}
	if q.OS != "" && q.OS != "windows" && q.OS != "linux" {
		return apperr.Invalid("os", "use windows or linux")
	}
	if len(q.Apps) > 20 {
		return apperr.Invalid("apps", "too many values in a filter")
	}
	for _, a := range q.Apps {
		if !appRE.MatchString(a) {
			return apperr.Invalid("apps", "is not an application name")
		}
	}
	q.codeSet, q.levelSet = nil, nil
	if len(q.Codes) > 0 {
		q.codeSet = map[string]bool{}
		for _, c := range q.Codes {
			c = strings.TrimSpace(c)
			if c == "" || len(c) > 40 {
				return apperr.Invalid("codes", "is not an event code")
			}
			q.codeSet[c] = true
		}
	}
	if len(q.Levels) > 0 {
		q.levelSet = map[string]bool{}
		for _, l := range q.Levels {
			switch l {
			case "debug", "info", "warn", "error":
				q.levelSet[l] = true
			default:
				return apperr.Invalid("levels", "use debug, info, warn or error")
			}
		}
	}
	q.needles = nil
	for field, v := range map[string]string{"user": q.User, "address": q.Address, "process": q.Process, "hash": q.Hash, "service": q.Service} {
		v = strings.TrimSpace(v)
		if len(v) > 200 {
			return apperr.Invalid(field, "is too long")
		}
		if v == "" {
			continue
		}
		names := map[string]bool{}
		for _, n := range fieldNames[field] {
			names[strings.ToLower(n)] = true
		}
		q.needles = append(q.needles, fieldNeedle{names: names, needle: strings.ToLower(v)})
	}
	q.Text = strings.TrimSpace(q.Text)
	if len(q.Text) > 200 {
		return apperr.Invalid("q", "is too long")
	}
	q.textNeedl = strings.ToLower(q.Text)
	return nil
}

// Reach is what a caller may read: the sites whose logs they may see, and of
// those the ones where they may also see command lines and script text.
type Reach struct {
	Sites     []uuid.UUID
	Sensitive map[uuid.UUID]bool
}

// FleetEvent is an event with where it came from.
type FleetEvent struct {
	Event
	Device uuid.UUID `json:"deviceId"`
	Org    uuid.UUID `json:"organizationId"`
	Site   uuid.UUID `json:"siteId"`
}

// FleetResult is what a search found.
type FleetResult struct {
	// Items are newest first, at most the query's limit.
	Items []FleetEvent
	// More says the range holds more matches than Items.
	More bool
	// Truncated says the search stopped at MaxFleetBlocks before covering the
	// range; Reached is how far back it got.
	Truncated bool
	Reached   time.Time
	// Blocks is how many blocks were opened.
	Blocks int
}

// matchEvent says whether an event of a site passes every filter.
func (q *FleetQuery) matchEvent(e logblock.Event, sensitive bool) bool {
	if q.codeSet != nil && !q.codeSet[e.ID] {
		return false
	}
	if q.levelSet != nil {
		l := e.Level
		if l == "" {
			l = "info"
		}
		if !q.levelSet[l] {
			return false
		}
	}
	for _, n := range q.needles {
		found := false
		for k, v := range e.Fields {
			if n.names[strings.ToLower(k)] && strings.Contains(strings.ToLower(v), n.needle) {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	return q.textNeedl == "" || matches(e, q.textNeedl, sensitive)
}

// probes are what a block's bloom filter must hold for the block to hold a
// match: the text filter's needle and each field filter's.
func (q *FleetQuery) probes() []logblock.Probe {
	var out []logblock.Probe
	if p, ok := logblock.NeedleProbe(q.textNeedl); ok {
		out = append(out, p)
	}
	for _, n := range q.needles {
		if p, ok := logblock.NeedleProbe(n.needle); ok {
			out = append(out, p)
		}
	}
	return out
}

type fleetBlock struct {
	id           int64
	device       uuid.UUID
	org, site    uuid.UUID
	source       string
	codec        string
	start, end   time.Time
	raw          int
	compressedBy []byte
}

// Fleet searches the blocks of the sites in reach, newest first, opening them
// through pool. progress, if given, is told how many blocks are done of how
// many there are to open. It stops when ctx ends, returning what it found so
// far with ctx's error.
func (s *Store) Fleet(ctx context.Context, scope database.Scope, pool *Pool, q FleetQuery, reach Reach, progress func(done, total int)) (*FleetResult, error) {
	if !s.Ready() {
		return nil, ErrUnavailable
	}
	res := &FleetResult{Items: []FleetEvent{}}
	if len(reach.Sites) == 0 {
		return res, nil
	}
	where := `site_id = ANY ($1) AND end_time >= $2 AND start_time <= $3 AND start_time >= $4`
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
	// A text or field filter skips blocks whose bloom filter lacks it.
	for _, p := range q.probes() {
		args = append(args, p.A, p.B)
		where += fmt.Sprintf(" AND easyrmm_bloom_has(bloom, $%d, $%d)", len(args)-1, len(args))
	}
	var total int
	err := s.db.ReadTx(ctx, scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM (SELECT 1 FROM log_blocks WHERE `+where+fmt.Sprintf(` LIMIT %d) x`, MaxFleetBlocks+1), args...).Scan(&total)
	})
	if err != nil {
		return res, fmt.Errorf("logstore: counting blocks: %w", s.unavailable(ctx, err))
	}
	if total > MaxFleetBlocks {
		res.Truncated, total = true, MaxFleetBlocks
	}
	if progress != nil {
		progress(0, total)
	}

	var hits []FleetEvent
	// The cursor: blocks come newest end first, then by id.
	cursorEnd, cursorID := q.Until.Add(maxSpan), int64(1<<62)
	keyed := where + fmt.Sprintf(` AND (end_time, id) < ($%d, $%d)`, len(args)+1, len(args)+2)
	for res.Blocks < total {
		var page []fleetBlock
		err := s.db.ReadTx(ctx, scope, func(tx pgx.Tx) error {
			rows, err := tx.Query(ctx, `SELECT id, device_id, organization_id, site_id, source, codec, start_time, end_time, raw_bytes, compressed_data
				FROM log_blocks WHERE `+keyed+fmt.Sprintf(` ORDER BY end_time DESC, id DESC LIMIT %d`, min(fleetPage, total-res.Blocks)),
				append(append([]any{}, args...), cursorEnd, cursorID)...)
			if err != nil {
				return err
			}
			defer rows.Close()
			for rows.Next() {
				var b fleetBlock
				if err := rows.Scan(&b.id, &b.device, &b.org, &b.site, &b.source, &b.codec, &b.start, &b.end, &b.raw, &b.compressedBy); err != nil {
					return err
				}
				page = append(page, b)
			}
			return rows.Err()
		})
		if err != nil {
			return s.finish(ctx, scope, res, hits, q.Limit), fmt.Errorf("logstore: reading blocks: %w", s.unavailable(ctx, err))
		}
		if len(page) == 0 {
			break
		}
		found := make([][]FleetEvent, len(page))
		var wg sync.WaitGroup
		for i, b := range page {
			wg.Go(func() {
				evs, err := pool.Open(ctx, b.codec, b.compressedBy, b.raw)
				if err != nil {
					if ctx.Err() == nil {
						s.log.Warn("a stored log block could not be opened", "device_id", b.device, "source", b.source, "error", err)
					}
					return
				}
				sens := reach.Sensitive[b.site]
				for _, e := range evs {
					if e.Time.Before(q.Since) || !e.Time.Before(q.Until) || !q.matchEvent(e, sens) {
						continue
					}
					found[i] = append(found[i], FleetEvent{Event: view(e, sens), Device: b.device, Org: b.org, Site: b.site})
				}
			})
		}
		wg.Wait()
		last := page[len(page)-1]
		cursorEnd, cursorID = last.end, last.id
		res.Blocks += len(page)
		res.Reached = last.end
		for _, f := range found {
			hits = append(hits, f...)
		}
		if progress != nil {
			progress(res.Blocks, total)
		}
		if err := ctx.Err(); err != nil {
			return s.finish(ctx, scope, res, hits, q.Limit), err
		}
		// Enough: the blocks still to come end no later than this one, so they
		// hold nothing newer than the limit's event.
		if len(hits) > q.Limit {
			sort.SliceStable(hits, func(i, j int) bool { return hits[i].Time.After(hits[j].Time) })
			hits = hits[:q.Limit+1]
			if last.end.Before(hits[q.Limit].Time) {
				res.Truncated = false
				break
			}
		}
	}
	return s.finish(ctx, scope, res, hits, q.Limit), nil
}

// finish sorts what was found, newest first, keeps the limit's worth and names
// the cause of the events EasyRMM itself made (a failure to read causes leaves
// them unnamed: the search still answers).
func (s *Store) finish(ctx context.Context, scope database.Scope, res *FleetResult, hits []FleetEvent, limit int) *FleetResult {
	sort.SliceStable(hits, func(i, j int) bool { return hits[i].Time.After(hits[j].Time) })
	if len(hits) > limit {
		res.More = true
		hits = hits[:limit]
	}
	if hits != nil {
		res.Items = hits
		s.attachCauses(ctx, scope, hits)
	}
	return res
}

// attachCauses sets Cause on the events an explained detection stands for.
func (s *Store) attachCauses(ctx context.Context, scope database.Scope, hits []FleetEvent) {
	seen := map[uuid.UUID]bool{}
	var devices []uuid.UUID
	since, until := hits[0].Time, hits[0].Time
	for _, h := range hits {
		if !seen[h.Device] {
			seen[h.Device] = true
			devices = append(devices, h.Device)
		}
		since, until = earliest(since, h.Time), latest(until, h.Time)
	}
	cctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
	defer cancel()
	var why map[causeKey]string
	err := s.db.ReadTx(cctx, scope, func(tx pgx.Tx) error {
		var err error
		why, err = causes(cctx, tx, devices, since.Add(-time.Minute), until)
		return err
	})
	if err != nil {
		s.log.Warn("log search: reading the causes of events failed", "error", err)
		return
	}
	for i := range hits {
		h := &hits[i]
		h.Cause = why[causeKey{h.Device, h.Source, h.ID, h.Time.UTC().Truncate(time.Minute).Unix()}]
	}
}

func earliest(a, b time.Time) time.Time {
	if b.Before(a) {
		return b
	}
	return a
}

func latest(a, b time.Time) time.Time {
	if b.After(a) {
		return b
	}
	return a
}
