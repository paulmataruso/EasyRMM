package logstore

import (
	"context"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Live tail (ADR-0060 amendment). Ingest already opens every block it stores;
// after the transaction commits it hands the events to the hub, which sends
// each subscriber the ones its filters pass, from the sites its caller may
// read, with command lines stripped for a caller who may not see them. The
// events are never stored a second time and nothing is read back: the hub is
// memory only. With more than one server instance a subscriber would see only
// its own instance's devices; LISTEN/NOTIFY is the answer then, and is not
// built.
const (
	// MaxTails is how many live views the server serves at once, and
	// MaxTailsPerPerson how many one person has.
	MaxTails          = 200
	MaxTailsPerPerson = 4
	// FollowLease is how long the agents of a followed device upload every
	// two seconds after the last renewal; the console renews while it watches.
	FollowLease = 60 * time.Second
	// FollowDevices is the most devices one live view asks agents to follow.
	// A view of more has them upload as usual (up to ten seconds behind).
	FollowDevices = 25
	tailQueue     = 256
)

// ErrTooManyTails is a live view refused for the limits above.
var ErrTooManyTails = apperr.TooMany("tails_running", "Too many live views are open. Close one and try again.", 10*time.Second)

type tailBatch struct {
	source string
	events []logblock.Event
}

// Hub fans stored events out to live views and keeps the follow leases.
type Hub struct {
	mu     sync.Mutex
	subs   map[*Sub]struct{}
	leases map[uuid.UUID]time.Time
	// onFollow is told when a device's lease starts or is renewed after it
	// has run low, so that the agent is told at once (not at its next
	// heartbeat).
	onFollow func(device uuid.UUID)
}

// Sub is one live view.
type Sub struct {
	// C delivers batches of events, oldest first within a batch.
	C       chan []FleetEvent
	owner   uuid.UUID
	q       FleetQuery
	sites   map[uuid.UUID]bool
	sens    map[uuid.UUID]bool
	dropped atomic.Int64
	hub     *Hub
}

// Dropped returns how many events were not delivered since the last call,
// because the view could not keep up.
func (s *Sub) Dropped() int64 { return s.dropped.Swap(0) }

// Close ends the view.
func (s *Sub) Close() {
	s.hub.mu.Lock()
	delete(s.hub.subs, s)
	s.hub.mu.Unlock()
}

// OnFollow sets who is told that a device is followed (the agent channel).
func (s *Store) OnFollow(f func(device uuid.UUID)) {
	s.tail.mu.Lock()
	s.tail.onFollow = f
	s.tail.mu.Unlock()
}

// FollowUntil is when a device's lease ends; zero if it has none.
func (s *Store) FollowUntil(device uuid.UUID) time.Time {
	if s == nil {
		return time.Time{}
	}
	s.tail.mu.Lock()
	defer s.tail.mu.Unlock()
	if t := s.tail.leases[device]; t.After(s.now()) {
		return t
	}
	return time.Time{}
}

// Follow starts or renews devices' leases, and tells who listens about the
// ones that were not running or had little left.
func (s *Store) Follow(devices []uuid.UUID) {
	now := s.now()
	until := now.Add(FollowLease)
	var tell []uuid.UUID
	s.tail.mu.Lock()
	if s.tail.leases == nil {
		s.tail.leases = map[uuid.UUID]time.Time{}
	}
	for id, t := range s.tail.leases {
		if !t.After(now) {
			delete(s.tail.leases, id)
		}
	}
	for _, id := range devices {
		if old := s.tail.leases[id]; old.Before(now.Add(FollowLease / 2)) {
			tell = append(tell, id)
		}
		s.tail.leases[id] = until
	}
	f := s.tail.onFollow
	s.tail.mu.Unlock()
	if f != nil {
		for _, id := range tell {
			f(id)
		}
	}
}

// publish hands a stored block's events to the views they match. It never
// blocks ingest: a view that is full loses the events and is told how many.
func (h *Hub) publish(d Device, source string, evs []logblock.Event) {
	h.mu.Lock()
	var subs []*Sub
	for s := range h.subs {
		if s.sites[d.Site] {
			subs = append(subs, s)
		}
	}
	h.mu.Unlock()
	for _, s := range subs {
		q := &s.q
		if len(q.Orgs) > 0 && !containsID(q.Orgs, d.Organization) ||
			len(q.Sites) > 0 && !containsID(q.Sites, d.Site) ||
			len(q.Devices) > 0 && !containsID(q.Devices, d.ID) || !q.matchSource(source) {
			continue
		}
		sens := s.sens[d.Site]
		var out []FleetEvent
		for _, e := range evs {
			if q.matchEvent(e, sens) {
				out = append(out, FleetEvent{Event: view(e, sens), Device: d.ID, Org: d.Organization, Site: d.Site})
			}
		}
		if len(out) == 0 {
			continue
		}
		select {
		case s.C <- out:
		default:
			s.dropped.Add(int64(len(out)))
		}
	}
}

func containsID(list []uuid.UUID, id uuid.UUID) bool {
	for _, v := range list {
		if v == id {
			return true
		}
	}
	return false
}

// Tail opens a live view for a caller: the sites they may read are fixed now,
// as in a search. It returns the view and the devices agents should follow
// (see FollowDevices); the caller renews them with Store.Follow while the view
// is open, and closes the view. The start is audited.
func (s *Service) Tail(ctx context.Context, c access.Caller, q FleetQuery) (*Sub, []uuid.UUID, error) {
	if !s.Available() {
		return nil, nil, ErrUnavailable
	}
	if !c.CanAnywhere(rbac.PermLogView) {
		return nil, nil, apperr.Forbidden()
	}
	now := s.store.now()
	q.Since, q.Until, q.Limit = now.Add(-time.Hour), now, 0
	if err := q.Normalise(now); err != nil {
		return nil, nil, err
	}
	reach, _, err := s.reach(ctx, c)
	if err != nil {
		return nil, nil, err
	}
	sub := &Sub{C: make(chan []FleetEvent, tailQueue), owner: c.Actor.ID, q: q, sites: map[uuid.UUID]bool{}, sens: reach.Sensitive, hub: &s.store.tail}
	for _, id := range reach.Sites {
		sub.sites[id] = true
	}
	h := &s.store.tail
	h.mu.Lock()
	mine := 0
	for o := range h.subs {
		if o.owner == sub.owner {
			mine++
		}
	}
	if len(h.subs) >= MaxTails || mine >= MaxTailsPerPerson {
		h.mu.Unlock()
		return nil, nil, ErrTooManyTails
	}
	if h.subs == nil {
		h.subs = map[*Sub]struct{}{}
	}
	h.subs[sub] = struct{}{}
	h.mu.Unlock()

	follow, err := s.followTargets(ctx, c, q, reach)
	if err != nil {
		sub.Close()
		return nil, nil, err
	}
	if err := s.recordTail(ctx, c, q); err != nil {
		sub.Close()
		return nil, nil, err
	}
	return sub, follow, nil
}

// followTargets are the devices the live view asks agents to follow: those it
// names, or those of the organizations and sites it narrows to, when there
// are few enough.
func (s *Service) followTargets(ctx context.Context, c access.Caller, q FleetQuery, reach Reach) ([]uuid.UUID, error) {
	if len(q.Devices) == 0 && len(q.Sites) == 0 && len(q.Orgs) == 0 {
		return nil, nil
	}
	var out []uuid.UUID
	err := s.main.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id FROM devices WHERE site_id = ANY ($1)
			AND (cardinality($2::uuid[]) = 0 OR organization_id = ANY ($2))
			AND (cardinality($3::uuid[]) = 0 OR site_id = ANY ($3))
			AND (cardinality($4::uuid[]) = 0 OR id = ANY ($4)) LIMIT $5`,
			reach.Sites, nonNil(q.Orgs), nonNil(q.Sites), nonNil(q.Devices), FollowDevices+1)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			out = append(out, id)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	if len(out) > FollowDevices {
		return nil, nil
	}
	return out, nil
}

func nonNil(l []uuid.UUID) []uuid.UUID {
	if l == nil {
		return []uuid.UUID{}
	}
	return l
}

// recordTail audits the start of a live view: who, and which filters, never
// an event.
func (s *Service) recordTail(ctx context.Context, c access.Caller, q FleetQuery) error {
	if s.fleet.audit == nil {
		return nil
	}
	details := map[string]any{}
	for k, v := range map[string][]string{"sources": q.Sources, "apps": q.Apps, "codes": q.Codes, "levels": q.Levels} {
		if len(v) > 0 {
			details[k] = v
		}
	}
	if q.OS != "" {
		details["os"] = q.OS
	}
	for k, v := range map[string]int{"organizations": len(q.Orgs), "sites": len(q.Sites), "devices": len(q.Devices)} {
		if v > 0 {
			details[k] = v
		}
	}
	if q.Text != "" {
		details["searched"] = true
	}
	org := uuid.Nil
	if len(q.Orgs) == 1 {
		org = q.Orgs[0]
	}
	return s.main.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return s.fleet.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "log.tail", OrganizationID: org, TargetType: "log_tail",
			TargetID: uuid.NewString(), Outcome: audit.Success, Details: details})
	})
}

// Renew keeps the follow leases of a live view's devices.
func (s *Service) Renew(devices []uuid.UUID) { s.store.Follow(devices) }

// Names resolves the names of the devices of events, in the caller's scope.
func (s *Service) Names(ctx context.Context, c access.Caller, evs []FleetEvent) ([]ViewEvent, error) {
	names, err := s.names(ctx, c, evs)
	if err != nil {
		return nil, err
	}
	out := make([]ViewEvent, 0, len(evs))
	for _, e := range evs {
		n := names[e.Device]
		out = append(out, ViewEvent{FleetEvent: e, DeviceName: n.device, OrgName: n.org, SiteName: n.site})
	}
	return out, nil
}
