package pkgindex

import (
	"context"
	"errors"
	"log/slog"
	"net/netip"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// lockPkgIndex is the advisory lock of the server that runs the daily refresh.
const lockPkgIndex int64 = 0x4552_4d4d_5049_4458 // "ERMMPIDX"

// Timing of the refresh.
const (
	// RefreshEvery is how long an index may go unasked.
	RefreshEvery = 24 * time.Hour
	// retryAfterError is how long a failed index waits before the next try.
	retryAfterError = time.Hour
	runLimit        = 45 * time.Minute
)

// checkEvery and firstCheckAfter are variables so that a test can shorten them.
var (
	checkEvery      = time.Hour
	firstCheckAfter = 20 * time.Second
)

// Config is what the service needs from the server.
type Config struct {
	// Env is the address policy's view of the server's networks.
	Env func() addrpolicy.Env
	// Enabled reports the instance switch for outbound lookups (Settings).
	// nil means on.
	Enabled func() bool
	Audit   *audit.Logger
	Log     *slog.Logger
	Version string
	// Resolve is the name lookup; nil is the system resolver (tests set it).
	Resolve func(ctx context.Context, host string) ([]netip.Addr, error)
}

// Service refreshes the index and answers searches from it.
type Service struct {
	db    *database.DB
	store *Store
	f     *fetcher
	cfg   Config
	log   *slog.Logger

	mu      sync.Mutex
	base    context.Context
	running bool
}

// New builds the service.
func New(db *database.DB, cfg Config) *Service {
	if cfg.Log == nil {
		cfg.Log = slog.Default()
	}
	return &Service{
		db: db, store: NewStore(db), cfg: cfg, log: cfg.Log, base: context.Background(),
		f: &fetcher{env: cfg.Env, resolve: cfg.Resolve, version: cfg.Version},
	}
}

// Store is the index's storage, for tests and the API.
func (s *Service) Store() *Store { return s.store }

func (s *Service) enabled() bool { return s.cfg.Enabled == nil || s.cfg.Enabled() }

// ReleaseFor names the index a computer of an OS release is searched in, and
// whether the index covers it. osID and osVersion are os-release ID and
// VERSION_ID; winget and Chocolatey do not depend on them.
func ReleaseFor(source, osID, osVersion string) (string, bool) {
	switch source {
	case SourceWinget, SourceChoco:
		return ReleaseAll, true
	case SourceApt:
		r := osID + ":" + osVersion
		_, ok := aptSuites[r]
		return r, ok
	case SourceDnf:
		major, _, _ := strings.Cut(osVersion, ".")
		r := osID + ":" + major
		return r, len(dnfRepos(r)) > 0
	}
	return "", false
}

// SourceOf is the package source a Linux OS installs with, empty when the
// index covers none of it.
func SourceOf(osID string) string {
	switch osID {
	case "ubuntu", "debian":
		return SourceApt
	case "fedora", "almalinux", "rocky":
		return SourceDnf
	}
	return ""
}

// Targets lists what the index should hold: winget and Chocolatey always, and
// the apt and dnf releases that at least one computer runs.
func (s *Service) Targets(ctx context.Context) ([]Target, error) {
	out := []Target{{SourceWinget, ReleaseAll}, {SourceChoco, ReleaseAll}}
	var found []Target
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT DISTINCT i.data->'os'->>'id', i.data->'os'->>'version'
			FROM device_inventory i JOIN devices d ON d.id = i.device_id
			WHERE d.platform = 'linux' AND d.replaced_at IS NULL`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id, ver *string
			if err := rows.Scan(&id, &ver); err != nil {
				return err
			}
			if id == nil || ver == nil {
				continue
			}
			if src := SourceOf(*id); src != "" {
				if rel, ok := ReleaseFor(src, *id, *ver); ok {
					found = append(found, Target{src, rel})
				}
			}
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	sort.Slice(found, func(i, j int) bool {
		if found[i].Source != found[j].Source {
			return found[i].Source < found[j].Source
		}
		return found[i].Release < found[j].Release
	})
	for i, t := range found {
		if i == 0 || t != found[i-1] {
			out = append(out, t)
		}
	}
	return out, nil
}

// refreshOne brings one target up to date. It records a failure for people to
// read and returns it; the rows of the last good run stay.
func (s *Service) refreshOne(ctx context.Context, t Target) error {
	st, _, err := s.store.GetState(ctx, t)
	if err != nil {
		return err
	}
	var rows []Row
	var val map[string]string
	switch t.Source {
	case SourceWinget:
		rows, val, err = s.f.fetchWinget(ctx, st.Validators)
	case SourceChoco:
		rows, val, err = s.f.fetchChoco(ctx)
	case SourceApt:
		rows, val, err = s.f.fetchApt(ctx, t.Release, st.Validators)
	case SourceDnf:
		rows, val, err = s.f.fetchDnf(ctx, t.Release, st.Validators)
	default:
		return errors.New("unknown source")
	}
	switch {
	case errors.Is(err, errNotModified):
		return s.store.MarkChecked(ctx, t)
	case err != nil:
		if ctx.Err() != nil {
			return ctx.Err()
		}
		msg := t.Source + " " + t.Release + ": " + err.Error() + "."
		if t.Release == ReleaseAll {
			msg = t.Source + ": " + err.Error() + "."
		}
		s.log.Warn("package index refresh failed", "source", t.Source, "release", t.Release, "reason", err.Error())
		_ = s.store.MarkFailed(context.WithoutCancel(ctx), t, msg)
		return err
	}
	if err := s.store.Replace(ctx, t, rows, val); err != nil {
		if ctx.Err() == nil {
			s.log.Error("package index could not be stored", "source", t.Source, "release", t.Release, "error", err)
			_ = s.store.MarkFailed(context.WithoutCancel(ctx), t, t.Source+": the index could not be stored.")
		}
		return err
	}
	s.log.Info("package index refreshed", "source", t.Source, "release", t.Release, "rows", len(rows))
	return nil
}

// due reports whether a target should be asked now.
func due(st State, known bool, now time.Time) bool {
	switch {
	case !known || st.CheckedAt == nil:
		return true
	case st.Error != "":
		return now.Sub(*st.CheckedAt) >= retryAfterError
	}
	return now.Sub(*st.CheckedAt) >= RefreshEvery
}

// runDue refreshes the targets that are due (all of them when force).
func (s *Service) runDue(ctx context.Context, force bool) {
	if !s.enabled() {
		return
	}
	ts, err := s.Targets(ctx)
	if err != nil {
		if ctx.Err() == nil {
			s.log.Warn("package index: the releases in use could not be read", "error", err)
		}
		return
	}
	for _, t := range ts {
		if ctx.Err() != nil {
			return
		}
		st, known, err := s.store.GetState(ctx, t)
		if err != nil {
			continue
		}
		if force || due(st, known, time.Now()) {
			_ = s.refreshOne(ctx, t)
		}
	}
}

// Run is the daily refresh: one server at a time (an advisory lock), checking
// every hour which indexes are due, and the first one a minute after start.
func (s *Service) Run(ctx context.Context) {
	s.mu.Lock()
	s.base = ctx
	s.mu.Unlock()
	lead := s.db.Leader(lockPkgIndex)
	defer lead.Close()
	wait := firstCheckAfter
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
		wait = checkEvery
		ok, err := lead.Lead(ctx)
		if err != nil || !ok {
			continue
		}
		rctx, cancel := context.WithTimeout(ctx, runLimit)
		s.runDue(rctx, false)
		cancel()
	}
}

// ErrBusy says a refresh is already running.
var ErrBusy = apperr.Conflict("refresh_running", "The package index is already being refreshed.")

// RefreshNow starts a refresh of every index in the background and returns at
// once. It needs software.manage and is audited. It runs on the server that
// got the request.
func (s *Service) RefreshNow(ctx context.Context, c access.Caller) error {
	if !c.CanAnywhere(rbac.PermSoftwareManage) {
		return apperr.Forbidden()
	}
	if !s.enabled() {
		return apperr.Invalid("enabled", "Package lookups from this server are turned off in Settings, General.")
	}
	s.mu.Lock()
	if s.running {
		s.mu.Unlock()
		return ErrBusy
	}
	s.running = true
	base := s.base
	s.mu.Unlock()
	if s.cfg.Audit != nil {
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return s.cfg.Audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "software.package_index_refresh",
				TargetType: "setting", TargetID: "package_index", Outcome: audit.Success})
		})
		if err != nil {
			s.mu.Lock()
			s.running = false
			s.mu.Unlock()
			return err
		}
	}
	go func() {
		rctx, cancel := context.WithTimeout(context.WithoutCancel(base), runLimit)
		defer cancel()
		defer func() {
			s.mu.Lock()
			s.running = false
			s.mu.Unlock()
		}()
		s.runDue(rctx, true)
	}()
	return nil
}

// Status is what the console shows about the index.
type Status struct {
	Enabled    bool
	Refreshing bool
	Indexes    []State
}

// Status reports the state of every index.
func (s *Service) Status(ctx context.Context) (Status, error) {
	sts, err := s.store.States(ctx)
	if err != nil {
		return Status{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return Status{Enabled: s.enabled(), Refreshing: s.running, Indexes: sts}, nil
}

// Answer is a search of the index.
type Answer struct {
	Hits      []Hit
	Truncated bool
	Release   string
	// IndexedAt is when the index was last loaded.
	IndexedAt *time.Time
}

// Search answers a package search from the index. ok is false when it has no
// index for what the caller needs (no such release, not loaded yet, no
// computer to take the release from): the caller falls back to a search on a
// computer. A computer named by device must be one the caller may manage
// software on.
func (s *Service) Search(ctx context.Context, c access.Caller, source, q string, device uuid.UUID) (*Answer, bool, error) {
	rel, ok, err := s.releaseOf(ctx, c, source, device)
	if err != nil || !ok {
		return nil, false, err
	}
	hits, trunc, st, found, err := s.store.Search(ctx, Target{source, rel}, q)
	if err != nil || !found {
		return nil, false, err
	}
	return &Answer{Hits: hits, Truncated: trunc, Release: rel, IndexedAt: st.FetchedAt}, true, nil
}

// releaseOf finds the release to search: fixed for winget and Chocolatey, the
// named computer's for apt and dnf, else the one most of the caller's visible
// Linux computers run.
func (s *Service) releaseOf(ctx context.Context, c access.Caller, source string, device uuid.UUID) (string, bool, error) {
	if source == SourceWinget || source == SourceChoco {
		return ReleaseAll, true, nil
	}
	type osrow struct {
		id, ver *string
		org     uuid.UUID
		site    uuid.UUID
		n       int
	}
	var rows []osrow
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var q string
		var args []any
		if device != uuid.Nil {
			q = `SELECT i.data->'os'->>'id', i.data->'os'->>'version', d.organization_id, d.site_id, 1
				FROM device_inventory i JOIN devices d ON d.id = i.device_id WHERE d.id = $1`
			args = []any{device}
		} else {
			q = `SELECT i.data->'os'->>'id', i.data->'os'->>'version', d.organization_id, d.site_id, count(*)::int
				FROM device_inventory i JOIN devices d ON d.id = i.device_id
				WHERE d.platform = 'linux' AND d.replaced_at IS NULL
				GROUP BY 1, 2, 3, 4`
		}
		rs, err := tx.Query(ctx, q, args...)
		if err != nil {
			return err
		}
		defer rs.Close()
		for rs.Next() {
			var r osrow
			if err := rs.Scan(&r.id, &r.ver, &r.org, &r.site, &r.n); err != nil {
				return err
			}
			rows = append(rows, r)
		}
		return rs.Err()
	})
	if err != nil {
		return "", false, err
	}
	counts := map[string]int{}
	for _, r := range rows {
		if r.id == nil || r.ver == nil || SourceOf(*r.id) != source || !c.Can(rbac.PermSoftwareManage, rbac.Site(r.org, r.site)) {
			continue
		}
		if rel, ok := ReleaseFor(source, *r.id, *r.ver); ok {
			counts[rel] += r.n
		}
	}
	best, bestN := "", 0
	for rel, n := range counts {
		if n > bestN || (n == bestN && rel < best) {
			best, bestN = rel, n
		}
	}
	return best, best != "", nil
}
