package logstore

import (
	"context"
	"errors"
	"maps"
	"slices"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Limits of searches over many devices (ADR-0060, Searching and viewing).
const (
	// ForegroundWait is how long a request waits for its search before it
	// answers with what it has and lets the search go on in the background.
	ForegroundWait = 10 * time.Second
	// KeepResults is how long a finished search's results are kept.
	KeepResults = time.Hour
	// MaxSearchesPerPerson is how many searches one person may run at once.
	MaxSearchesPerPerson = 2
	// maxKept is how many searches a person has at a time, running or kept.
	maxKept = 20
	// PageSize is how many events a read of a search returns at most.
	PageSize = 200
)

// Search states.
const (
	SearchRunning  = "running"
	SearchDone     = "done"
	SearchFailed   = "failed"
	SearchCanceled = "canceled"
)

// ErrNoSearch is a search that does not exist, is not the caller's, or has
// been forgotten.
var ErrNoSearch = apperr.NotFound()

type search struct {
	id     uuid.UUID
	owner  uuid.UUID
	query  FleetQuery
	cancel context.CancelFunc
	done   chan struct{}
	// export marks the place an export holds among a person's running
	// searches; it is not listed or readable.
	export bool

	mu          sync.Mutex
	status      string
	started     time.Time
	finished    time.Time
	blocksDone  int
	blocksTotal int
	result      *FleetResult
	problem     string
}

// SearchView is a search as the console shows it.
type SearchView struct {
	ID          uuid.UUID  `json:"id"`
	Status      string     `json:"status"`
	Query       FleetQuery `json:"query"`
	StartedAt   time.Time  `json:"startedAt"`
	FinishedAt  *time.Time `json:"finishedAt,omitempty"`
	BlocksDone  int        `json:"blocksDone"`
	BlocksTotal int        `json:"blocksTotal"`
	// Reached is how far back the search got (the newest end of the blocks
	// it opened last), while it runs or when it stopped early.
	Reached *time.Time `json:"reached,omitempty"`
	// Total is how many events are kept; More says the range held more;
	// Truncated that it stopped at the most blocks one search opens.
	Total     int  `json:"total"`
	More      bool `json:"more"`
	Truncated bool `json:"truncated"`
	// Items are a page of the kept events, newest first.
	Items  []ViewEvent `json:"items"`
	Offset int         `json:"offset"`
	// Error says why a failed search failed.
	Error string `json:"error,omitempty"`
	// ExpiresAt is when a finished search's results are forgotten.
	ExpiresAt *time.Time `json:"expiresAt,omitempty"`
}

// ViewEvent is an event with the names of its device, organization and site.
type ViewEvent struct {
	FleetEvent
	DeviceName string `json:"deviceName"`
	OrgName    string `json:"organizationName"`
	SiteName   string `json:"siteName"`
}

type fleetState struct {
	pool *Pool
	// foreground is how long a request waits for its search.
	foreground time.Duration
	mu         sync.Mutex
	byID       map[uuid.UUID]*search
	// audit records searches and exports; nil records nothing.
	audit *audit.Logger
}

func newFleetState(p *Pool) fleetState {
	return fleetState{pool: p, foreground: ForegroundWait, byID: map[uuid.UUID]*search{}}
}

// WithAudit has searches and exports recorded in the audit log.
func (s *Service) WithAudit(a *audit.Logger) *Service {
	s.fleet.audit = a
	return s
}

// reach finds the sites whose logs the caller may read, and where they may
// also read command lines: log.view and log.view_sensitive at each site.
func (s *Service) reach(ctx context.Context, c access.Caller) (Reach, map[uuid.UUID]uuid.UUID, error) {
	r := Reach{Sensitive: map[uuid.UUID]bool{}}
	orgOf := map[uuid.UUID]uuid.UUID{}
	err := s.main.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, organization_id FROM sites ORDER BY id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var site, org uuid.UUID
			if err := rows.Scan(&site, &org); err != nil {
				return err
			}
			where := rbac.Site(org, site)
			if !c.Can(rbac.PermLogView, where) {
				continue
			}
			r.Sites = append(r.Sites, site)
			orgOf[site] = org
			if c.Can(rbac.PermLogViewSensitive, where) {
				r.Sensitive[site] = true
			}
		}
		return rows.Err()
	})
	return r, orgOf, err
}

// Start begins a search of the caller's sites. It answers within
// ForegroundWait with what the search has: finished, or still running, which
// the caller then asks about by its ID. A caller who goes away before that
// stops the search.
func (s *Service) Start(ctx context.Context, c access.Caller, q FleetQuery) (*SearchView, error) {
	if !s.Available() {
		return nil, ErrUnavailable
	}
	if !c.CanAnywhere(rbac.PermLogView) {
		return nil, apperr.Forbidden()
	}
	if err := q.Normalise(s.store.now()); err != nil {
		return nil, err
	}
	sr := &search{id: uuid.New(), owner: c.Actor.ID, query: q, done: make(chan struct{}), status: SearchRunning, started: s.store.now()}
	bg, cancel := context.WithCancel(context.Background())
	sr.cancel = cancel
	if err := s.admit(sr); err != nil {
		cancel()
		return nil, err
	}
	reach, _, err := s.reach(ctx, c)
	if err != nil {
		cancel()
		s.drop(sr.id)
		return nil, err
	}

	go s.run(bg, c, sr, reach)

	select {
	case <-sr.done:
	case <-time.After(s.fleet.foreground):
	case <-ctx.Done():
		// The caller went away within the wait: nobody is looking.
		sr.cancel()
		return nil, ctx.Err()
	}
	return s.view(ctx, c, sr, 0, PageSize)
}

// admit registers a search or an export's place, unless its person already has
// the most they may run or keep.
func (s *Service) admit(sr *search) error {
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	s.forget(s.store.now())
	running, kept := 0, 0
	for _, o := range s.fleet.byID {
		if o.owner != sr.owner {
			continue
		}
		if o.export {
			running++
			continue
		}
		kept++
		o.mu.Lock()
		if o.status == SearchRunning {
			running++
		}
		o.mu.Unlock()
	}
	switch {
	case running >= MaxSearchesPerPerson:
		return apperr.TooMany("searches_running", "Two searches are already running. Wait for one to finish or stop it.", 10*time.Second)
	case kept >= maxKept && !sr.export:
		return apperr.TooMany("searches_kept", "Too many searches are kept. Delete some of them.", 0)
	}
	s.fleet.byID[sr.id] = sr
	return nil
}

func (s *Service) drop(id uuid.UUID) {
	s.fleet.mu.Lock()
	delete(s.fleet.byID, id)
	s.fleet.mu.Unlock()
}

// run does a search and records what it found.
func (s *Service) run(ctx context.Context, c access.Caller, sr *search, reach Reach) {
	defer close(sr.done)
	defer sr.cancel()
	res, err := s.store.Fleet(ctx, c.Scope, s.fleet.pool, sr.query, reach, func(done, total int) {
		sr.mu.Lock()
		sr.blocksDone, sr.blocksTotal = done, total
		sr.mu.Unlock()
	})
	sr.mu.Lock()
	sr.result = res
	sr.finished = s.store.now()
	switch {
	case errors.Is(err, context.Canceled):
		sr.status = SearchCanceled
	case err != nil:
		sr.status, sr.problem = SearchFailed, "The search could not finish."
		if errors.Is(err, ErrUnavailable) {
			sr.problem = "The log store is not available."
		}
		s.store.log.Warn("a log search failed", "error", err)
	default:
		sr.status = SearchDone
	}
	status := sr.status
	sr.mu.Unlock()
	if status == SearchDone {
		if err := s.record(ctx, c, "log.search", sr.id, sr.query, res.Items, len(res.Items)); err != nil {
			s.store.log.Warn("recording a log search failed", "error", err)
		}
	}
}

// forget drops finished searches whose results are older than KeepResults.
// Called with fleet.mu held.
func (s *Service) forget(now time.Time) {
	for id, sr := range s.fleet.byID {
		sr.mu.Lock()
		old := sr.status != SearchRunning && now.Sub(sr.finished) > KeepResults
		sr.mu.Unlock()
		if old {
			delete(s.fleet.byID, id)
		}
	}
}

// own finds a caller's search.
func (s *Service) own(c access.Caller, id uuid.UUID) (*search, error) {
	s.fleet.mu.Lock()
	defer s.fleet.mu.Unlock()
	s.forget(s.store.now())
	sr := s.fleet.byID[id]
	if sr == nil || sr.owner != c.Actor.ID || sr.export {
		return nil, ErrNoSearch
	}
	return sr, nil
}

// Get reads a search of the caller's: its progress, and a page of its results.
func (s *Service) Get(ctx context.Context, c access.Caller, id uuid.UUID, offset, limit int) (*SearchView, error) {
	sr, err := s.own(c, id)
	if err != nil {
		return nil, err
	}
	return s.view(ctx, c, sr, offset, limit)
}

// List returns the caller's searches, newest first, without their events.
func (s *Service) List(ctx context.Context, c access.Caller) ([]*SearchView, error) {
	if !s.Available() { // log collection is off: the same answer as Start and the other routes
		return nil, ErrUnavailable
	}
	s.fleet.mu.Lock()
	s.forget(s.store.now())
	var mine []*search
	for _, sr := range s.fleet.byID {
		if sr.owner == c.Actor.ID && !sr.export {
			mine = append(mine, sr)
		}
	}
	s.fleet.mu.Unlock()
	slices.SortFunc(mine, func(a, b *search) int { return b.started.Compare(a.started) })
	out := make([]*SearchView, 0, len(mine))
	for _, sr := range mine {
		v, err := s.view(ctx, c, sr, 0, 0)
		if err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, nil
}

// Cancel stops a running search, or forgets a finished one.
func (s *Service) Cancel(c access.Caller, id uuid.UUID) error {
	sr, err := s.own(c, id)
	if err != nil {
		return err
	}
	sr.cancel()
	s.fleet.mu.Lock()
	delete(s.fleet.byID, id)
	s.fleet.mu.Unlock()
	return nil
}

// view builds a search's view with a page of its results, naming devices.
func (s *Service) view(ctx context.Context, c access.Caller, sr *search, offset, limit int) (*SearchView, error) {
	sr.mu.Lock()
	v := &SearchView{ID: sr.id, Status: sr.status, Query: sr.query, StartedAt: sr.started, BlocksDone: sr.blocksDone, BlocksTotal: sr.blocksTotal,
		Error: sr.problem, Items: []ViewEvent{}, Offset: offset}
	var items []FleetEvent
	if r := sr.result; r != nil {
		v.Total, v.More, v.Truncated = len(r.Items), r.More, r.Truncated
		if !r.Reached.IsZero() {
			at := r.Reached
			v.Reached = &at
		}
		if sr.status == SearchCanceled || sr.status == SearchFailed {
			v.Truncated = true
		}
		if offset < 0 {
			offset = 0
		}
		if offset < len(r.Items) && limit > 0 {
			items = r.Items[offset:min(len(r.Items), offset+min(limit, PageSize))]
		}
	}
	if sr.status != SearchRunning {
		fin := sr.finished
		v.FinishedAt = &fin
		exp := fin.Add(KeepResults)
		v.ExpiresAt = &exp
	}
	sr.mu.Unlock()
	names, err := s.names(ctx, c, items)
	if err != nil {
		return nil, err
	}
	for _, e := range items {
		n := names[e.Device]
		v.Items = append(v.Items, ViewEvent{FleetEvent: e, DeviceName: n.device, OrgName: n.org, SiteName: n.site})
	}
	return v, nil
}

type nameSet struct{ device, org, site string }

// names looks up the names of the devices in events, in the caller's scope.
func (s *Service) names(ctx context.Context, c access.Caller, evs []FleetEvent) (map[uuid.UUID]nameSet, error) {
	out := map[uuid.UUID]nameSet{}
	if len(evs) == 0 {
		return out, nil
	}
	ids := map[uuid.UUID]bool{}
	for _, e := range evs {
		ids[e.Device] = true
	}
	err := s.main.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.id, d.name, o.name, si.name FROM devices d
			JOIN organizations o ON o.id = d.organization_id JOIN sites si ON si.id = d.site_id WHERE d.id = ANY ($1)`, slices.Collect(maps.Keys(ids)))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			var n nameSet
			if err := rows.Scan(&id, &n.device, &n.org, &n.site); err != nil {
				return err
			}
			out[id] = n
		}
		return rows.Err()
	})
	return out, err
}

// Export runs the search a caller kept again, up to MaxFleetLimit events, and
// hands the events to write. It counts as one of the caller's running searches
// while it runs, and is audited like the search.
func (s *Service) Export(ctx context.Context, c access.Caller, id uuid.UUID, write func(events []ViewEvent, sensitive bool) error) error {
	if !s.Available() {
		return ErrUnavailable
	}
	sr, err := s.own(c, id)
	if err != nil {
		return err
	}
	q := sr.query
	q.Limit = MaxFleetLimit
	if err := q.Normalise(s.store.now()); err != nil {
		return err
	}
	reach, _, err := s.reach(ctx, c)
	if err != nil {
		return err
	}
	// An export holds a place among the caller's running searches.
	ex := &search{id: uuid.New(), owner: c.Actor.ID, status: SearchRunning, started: s.store.now(), export: true}
	if err := s.admit(ex); err != nil {
		return err
	}
	defer s.drop(ex.id)
	res, err := s.store.Fleet(ctx, c.Scope, s.fleet.pool, q, reach, nil)
	if err != nil {
		return err
	}
	names, err := s.names(ctx, c, res.Items)
	if err != nil {
		return err
	}
	out := make([]ViewEvent, 0, len(res.Items))
	for _, e := range res.Items {
		n := names[e.Device]
		out = append(out, ViewEvent{FleetEvent: e, DeviceName: n.device, OrgName: n.org, SiteName: n.site})
	}
	// Recorded before the file is given, even if the client then goes away:
	// the data was produced.
	if err := s.record(context.WithoutCancel(ctx), c, "log.export", sr.id, sr.query, res.Items, len(res.Items)); err != nil {
		return err
	}
	return write(out, anySensitive(reach, res.Items))
}

// anySensitive says whether any event of the result came from a site where the
// caller may read command lines: whether an export has a column for them.
func anySensitive(r Reach, items []FleetEvent) bool {
	for _, e := range items {
		if r.Sensitive[e.Site] {
			return true
		}
	}
	return false
}

// record audits a search or an export: once for each organization whose
// events it returned, under that organization, and at platform level when it
// returned none. It records the filters and the count, never an event.
func (s *Service) record(ctx context.Context, c access.Caller, action string, id uuid.UUID, q FleetQuery, items []FleetEvent, n int) error {
	if s.fleet.audit == nil {
		return nil
	}
	details := map[string]any{"since": q.Since, "until": q.Until, "results": n}
	for k, v := range map[string][]string{"sources": q.Sources, "codes": q.Codes, "levels": q.Levels} {
		if len(v) > 0 {
			details[k] = v
		}
	}
	for k, v := range map[string]string{"user": q.User, "address": q.Address, "process": q.Process, "hash": q.Hash, "service": q.Service} {
		if v != "" {
			details[k] = v
		}
	}
	if q.Text != "" {
		// What was searched for can itself be sensitive: it is recorded that
		// text was searched, not the text.
		details["searched"] = true
	}
	perOrg := map[uuid.UUID]int{}
	for _, e := range items {
		perOrg[e.Org]++
	}
	orgs := slices.SortedFunc(maps.Keys(perOrg), func(a, b uuid.UUID) int { return slices.Compare(a[:], b[:]) })
	event := func(org uuid.UUID, count int) audit.Event {
		d := maps.Clone(details)
		d["results"] = count
		if len(orgs) > 1 {
			d["totalResults"], d["organizations"] = n, len(orgs)
		}
		return audit.Event{Actor: c.Actor, Action: action, OrganizationID: org, TargetType: "log_search", TargetID: id.String(), Outcome: audit.Success, Details: d}
	}
	var events []audit.Event
	if len(orgs) == 0 {
		events = append(events, event(uuid.Nil, 0))
	}
	for _, org := range orgs {
		events = append(events, event(org, perOrg[org]))
	}
	return s.main.InTx(ctx, database.System, func(tx pgx.Tx) error {
		for _, e := range events {
			if err := s.fleet.audit.Write(ctx, tx, e); err != nil {
				return err
			}
		}
		return nil
	})
}
