// Package trmmimport imports clients, sites and computers from TacticalRMM
// (TRMM) and moves computers to EasyRMM by having TRMM run EasyRMM's own
// installer on them (ADR-0123).
//
// What it does to TRMM is fixed in calls.go: six calls, on the one address a
// super administrator typed, over HTTPS, following no redirect. It never
// sends DELETE, PUT or PATCH, never calls /api/v3/, never uses TRMM's bulk
// actions, and never removes TRMM's agent. The API key is never stored: the
// browser sends it with each request (it is used for that request), and a
// move run keeps it in memory for at most two hours, dropping it when the run
// ends, is stopped or the server stops. Nothing written to the database, a
// log, an audit record or an error holds it.
//
// TRMM's computers become expected computers, not devices: they make no
// alert, are in no device list or report and count in no month (ADR-0122).
// One becomes a device only when EasyRMM's own agent enrolls.
package trmmimport

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Audit actions (ADR-0123, section 8). None of them holds the key.
const (
	ActionConnect      = "trmm.connect"
	ActionPreview      = "trmm.preview"
	ActionImport       = "trmm.import"
	ActionMove         = "trmm.move"
	ActionMoveComputer = "trmm.move.computer"
	ActionMoveStop     = "trmm.move.stop"
	ActionLink         = "trmm.link"
)

// Limits.
const (
	// Parallel is how many install calls a run makes at once.
	Parallel = 4
	// KeyLife is how long a run keeps the key.
	KeyLife = 2 * time.Hour
	// TokenLife is how long a run's deployment tokens can enroll a computer.
	TokenLife = 24 * time.Hour
	// MaxSites and MaxComputers bound one import's allow-list and one run.
	MaxSites     = 500
	MaxComputers = 500
	// timezoneSample is how many computers of a new site are read for its
	// time zone.
	timezoneSample = 5
)

// Tokens makes and revokes a run's deployment tokens (agents.Service).
type Tokens interface {
	CreateImportToken(ctx context.Context, c access.Caller, siteID uuid.UUID, name string, maxUses int, life time.Duration) (uuid.UUID, string, error)
	RevokeToken(ctx context.Context, c access.Caller, id uuid.UUID) (*agents.Token, error)
}

// Deps are what the service is made with.
type Deps struct {
	DB     *database.DB
	Audit  *audit.Logger
	Tokens Tokens
	// Env is the address policy's view of this server's network.
	Env func() addrpolicy.Env
	Log *slog.Logger
	// Dial and RootCAs replace the address policy's dialer and the system's
	// certificate authorities. For tests only; nil in the server.
	Dial    func(ctx context.Context, network, addr string) (net.Conn, error)
	RootCAs *x509.CertPool
}

// Service runs imports and moves.
type Service struct {
	db        *database.DB
	audit     *audit.Logger
	tokens    Tokens
	env       func() addrpolicy.Env
	log       *slog.Logger
	dial      func(ctx context.Context, network, addr string) (net.Conn, error)
	roots     *x509.CertPool
	now       func() time.Time
	parallel  int
	keyLife   time.Duration
	heartbeat time.Duration
	stale     time.Duration

	mu        sync.Mutex
	addresses func() []Address
	onChange  []func()
	runs      map[uuid.UUID]*run
	// base is the context runs live in: the server's, once Run starts.
	base context.Context
}

// New builds the service.
func New(d Deps) (*Service, error) {
	if d.DB == nil || d.Audit == nil || d.Tokens == nil {
		return nil, errors.New("trmmimport: a database, an audit log and the deployment tokens are needed")
	}
	if d.Env == nil {
		d.Env = func() addrpolicy.Env { return addrpolicy.Env{} }
	}
	if d.Log == nil {
		d.Log = slog.Default()
	}
	return &Service{db: d.DB, audit: d.Audit, tokens: d.Tokens, env: d.Env, log: d.Log, dial: d.Dial, roots: d.RootCAs,
		now: time.Now, parallel: Parallel, keyLife: KeyLife, heartbeat: 30 * time.Second, stale: 2 * time.Minute,
		runs: map[uuid.UUID]*run{}, base: context.Background()}, nil
}

// SetAddresses gives the service this server's addresses a computer may
// install from, the first being the default.
func (s *Service) SetAddresses(f func() []Address) {
	s.mu.Lock()
	s.addresses = f
	s.mu.Unlock()
}

// OnChange has f called after an import made organizations or sites, as the
// tenancy service's own changes do (remote access, the patching engine).
func (s *Service) OnChange(f func()) {
	s.mu.Lock()
	s.onChange = append(s.onChange, f)
	s.mu.Unlock()
}

func (s *Service) changed() {
	s.mu.Lock()
	fs := slices.Clone(s.onChange)
	s.mu.Unlock()
	for _, f := range fs {
		f()
	}
}

// requireSuper: the import is a super administrator's (ADR-0123, section 2).
func requireSuper(c access.Caller) error {
	if c.Principal == nil || !c.Principal.IsSuperAdmin() {
		return apperr.Forbidden()
	}
	return nil
}

// client makes a client for an import's address with the key of this request.
func (s *Service) client(address, pin, key string) (*Client, error) {
	if err := CheckKey(key); err != nil {
		return nil, err
	}
	return newClient(clientConfig{address: address, key: key, pin: pin, env: s.env(), dial: s.dial, roots: s.roots})
}

// cleanText squeezes control characters and spaces out of a name TRMM gave
// and cuts it to max characters.
func cleanText(s string, maxRunes int) string {
	s = strings.ToValidUTF8(s, "")
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, s)
	s = strings.Join(strings.Fields(s), " ")
	if utf8.RuneCountInString(s) > maxRunes {
		s = string([]rune(s)[:maxRunes])
	}
	return strings.TrimSpace(s)
}

// ChosenSite is a TRMM site of an import's allow-list.
type ChosenSite struct {
	ID         int64  `json:"id"`
	Name       string `json:"name"`
	ClientID   int64  `json:"clientId"`
	ClientName string `json:"clientName"`
	// Agents are the computers picked under the site, by TRMM's agent IDs.
	// With none the whole site is imported; with some only these, each to the
	// site chosen for it, and the TRMM site itself goes nowhere.
	Agents []string `json:"agents,omitempty"`
}

func (cs ChosenSite) picked() bool { return len(cs.Agents) > 0 }

// SeenCounts is what the key could see at Connect.
type SeenCounts struct {
	Clients   int `json:"clients"`
	Sites     int `json:"sites"`
	Computers int `json:"computers"`
}

// Import is one run of the wizard.
type Import struct {
	ID      uuid.UUID `json:"id"`
	Address string    `json:"address"`
	// CertificateSHA256 is the pinned certificate's fingerprint (AB:CD:…),
	// empty when the certificate is verified as usual.
	CertificateSHA256 string         `json:"certificateSha256"`
	Version           string         `json:"version"`
	CreatedBy         string         `json:"createdBy"`
	CreatedAt         time.Time      `json:"createdAt"`
	Seen              SeenCounts     `json:"seen"`
	Sites             []ChosenSite   `json:"sites"`
	SitesChosenAt     *time.Time     `json:"sitesChosenAt"`
	PreviewedAt       *time.Time     `json:"previewedAt"`
	ImportedAt        *time.Time     `json:"importedAt"`
	ImportCounts      map[string]int `json:"importCounts"`
	// ActiveRunID is a move run that has computers left to call.
	ActiveRunID *uuid.UUID `json:"activeRunId"`
	// pin is the certificate's SHA-256 in hex, for the client.
	pin string
}

func (imp *Import) siteIDs() []int64 {
	out := make([]int64, 0, len(imp.Sites))
	for _, cs := range imp.Sites {
		out = append(out, cs.ID)
	}
	return out
}

// wholeSiteIDs are the TRMM sites imported whole. With pickedAgentIDs it says
// which expected computers are the import's.
func (imp *Import) wholeSiteIDs() []int64 {
	out := []int64{}
	for _, cs := range imp.Sites {
		if !cs.picked() {
			out = append(out, cs.ID)
		}
	}
	return out
}

func (imp *Import) pickedAgentIDs() []string {
	out := []string{}
	for _, cs := range imp.Sites {
		out = append(out, cs.Agents...)
	}
	return out
}

// covers says whether a computer TRMM now has in site is still the import's:
// the site is imported whole, or the computer was picked and is in one of the
// import's sites.
func (imp *Import) covers(site int64, agent string) bool {
	return slices.Contains(imp.wholeSiteIDs(), site) ||
		slices.Contains(imp.siteIDs(), site) && slices.Contains(imp.pickedAgentIDs(), agent)
}

const importColumns = `i.id, i.address, i.certificate_sha256, i.trmm_version, coalesce(u.email, i.created_by_label), i.created_at, i.seen, i.sites,
	i.sites_chosen_at, i.previewed_at, i.imported_at, i.import_counts,
	(SELECT m.run_id FROM trmm_moves m WHERE m.import_id = i.id AND m.outcome IN ('queued', 'calling') LIMIT 1)`

func scanImport(row pgx.Row) (*Import, error) {
	var imp Import
	var seen, sites, counts []byte
	if err := row.Scan(&imp.ID, &imp.Address, &imp.pin, &imp.Version, &imp.CreatedBy, &imp.CreatedAt, &seen, &sites,
		&imp.SitesChosenAt, &imp.PreviewedAt, &imp.ImportedAt, &counts, &imp.ActiveRunID); err != nil {
		return nil, err
	}
	_ = json.Unmarshal(seen, &imp.Seen)
	imp.Sites = []ChosenSite{}
	_ = json.Unmarshal(sites, &imp.Sites)
	imp.ImportCounts = map[string]int{}
	_ = json.Unmarshal(counts, &imp.ImportCounts)
	if imp.pin != "" {
		imp.CertificateSHA256 = formatFingerprint(imp.pin)
	}
	return &imp, nil
}

func (s *Service) loadImport(ctx context.Context, tx pgx.Tx, id uuid.UUID) (*Import, error) {
	imp, err := scanImport(tx.QueryRow(ctx, `SELECT `+importColumns+` FROM trmm_imports i LEFT JOIN users u ON u.id = i.created_by WHERE i.id = $1`, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return imp, err
}

// GetImport returns one import.
func (s *Service) GetImport(ctx context.Context, c access.Caller, id uuid.UUID) (*Import, error) {
	if err := requireSuper(c); err != nil {
		return nil, err
	}
	var imp *Import
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		imp, err = s.loadImport(ctx, tx, id)
		return err
	})
	return imp, err
}

// ListImports returns the imports, newest first.
func (s *Service) ListImports(ctx context.Context, c access.Caller) ([]*Import, error) {
	if err := requireSuper(c); err != nil {
		return nil, err
	}
	out := []*Import{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+importColumns+` FROM trmm_imports i LEFT JOIN users u ON u.id = i.created_by
			ORDER BY i.created_at DESC LIMIT 200`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			imp, err := scanImport(rows)
			if err != nil {
				return err
			}
			out = append(out, imp)
		}
		return rows.Err()
	})
	return out, err
}

// Run ends, every minute, the move runs whose server is gone (their rows were
// left queued or calling without a heartbeat), revokes the deployment tokens
// of runs that ended, and stops this server's own runs when ctx ends.
func (s *Service) Run(ctx context.Context) {
	s.mu.Lock()
	s.base = ctx
	s.mu.Unlock()
	t := time.NewTicker(time.Minute)
	defer t.Stop()
	for {
		if err := s.Sweep(ctx); err != nil && ctx.Err() == nil {
			s.log.Warn("trmmimport: ending move runs whose server is gone failed", "error", err)
		}
		select {
		case <-ctx.Done():
			s.stopAll(ReasonServerStopped)
			return
		case <-t.C:
		}
	}
}

// Sweep is one round of Run.
func (s *Service) Sweep(ctx context.Context) error {
	live := s.liveRuns()
	sys := access.System("trmm import")
	type ended struct {
		run, token, computer uuid.UUID
		outcome, host, agent string
		org, site            uuid.UUID
	}
	var rows []ended
	var tokens []uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		rs, err := tx.Query(ctx, `UPDATE trmm_moves SET outcome = CASE outcome WHEN 'queued' THEN 'not_started' ELSE 'no_answer' END,
				reason = $3, finished_at = now()
			WHERE outcome IN ('queued', 'calling') AND heartbeat_at < $1 AND NOT (run_id = ANY ($2))
			RETURNING run_id, token_id, expected_computer_id, outcome, hostname, trmm_agent_id, organization_id, site_id`,
			s.now().Add(-s.stale), live, ReasonServerStopped)
		if err != nil {
			return err
		}
		for rs.Next() {
			var e ended
			if err := rs.Scan(&e.run, &e.token, &e.computer, &e.outcome, &e.host, &e.agent, &e.org, &e.site); err != nil {
				rs.Close()
				return err
			}
			rows = append(rows, e)
		}
		rs.Close()
		if err := rs.Err(); err != nil {
			return err
		}
		for _, e := range rows {
			if err := s.audit.Write(ctx, tx, audit.Event{Actor: sys.Actor, Action: ActionMoveComputer, Outcome: audit.Failure,
				OrganizationID: e.org, SiteID: e.site, TargetType: "trmm_expected_computer", TargetID: e.computer.String(),
				Details: map[string]any{"runId": e.run.String(), "trmmAgentId": e.agent, "hostname": e.host, "outcome": e.outcome,
					"reason": ReasonServerStopped}}); err != nil {
				return err
			}
		}
		// The tokens of runs with nothing left to call that are not revoked.
		tr, err := tx.Query(ctx, `SELECT DISTINCT m.token_id FROM trmm_moves m JOIN enrollment_tokens t ON t.id = m.token_id
			WHERE t.revoked_at IS NULL AND t.expires_at > now() AND NOT (m.run_id = ANY ($1))
			  AND NOT EXISTS (SELECT 1 FROM trmm_moves o WHERE o.run_id = m.run_id AND o.outcome IN ('queued', 'calling'))`, live)
		if err != nil {
			return err
		}
		defer tr.Close()
		for tr.Next() {
			var id uuid.UUID
			if err := tr.Scan(&id); err != nil {
				return err
			}
			tokens = append(tokens, id)
		}
		return tr.Err()
	})
	if err != nil {
		return err
	}
	for _, id := range tokens {
		if _, err := s.tokens.RevokeToken(ctx, sys, id); err != nil && !errors.Is(err, apperr.ErrNotFound) {
			return fmt.Errorf("trmmimport: revoking a run's token: %w", err)
		}
	}
	return nil
}
