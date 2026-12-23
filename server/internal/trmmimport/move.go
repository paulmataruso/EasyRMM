package trmmimport

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Moving computers (ADR-0123, section 5): the person chooses computers of the
// import's sites; one deployment token per site and run, site-bound, expiring
// after a day, usable as many times as computers were chosen there, revoked
// when the run ends; four install calls at once; before each, the computer's
// detail is read, and the call is made only if it is still in one of the
// import's sites, online, and a platform that can move. A call is never
// repeated by itself.

// Outcomes of one install call.
const (
	OutcomeQueued      = "queued"
	OutcomeCalling     = "calling"
	OutcomeInstalled   = "installed"
	OutcomeAlready     = "already_enrolled"
	OutcomeFailed      = "failed"
	OutcomeUnreachable = "unreachable"
	OutcomeRefused     = "refused"
	OutcomeNoAnswer    = "no_answer"
	OutcomeNotStarted  = "not_started"
	OutcomeError       = "error"
)

// Reasons of a move.
const (
	ReasonMovedSite       = "moved_site"
	ReasonNotOnline       = "not_online"
	ReasonPlatform        = "platform"
	ReasonGoneFromTRMM    = "gone_from_trmm"
	ReasonKeyRefused      = "key_refused"
	ReasonKeyExpired      = "key_expired"
	ReasonStopped         = "stopped"
	ReasonServerStopped   = "server_stopped"
	ReasonTRMMTimeout     = "trmm_timeout"
	ReasonNATSDown        = "trmm_nats_down"
	ReasonTRMMUnreachable = "trmm_unreachable"
	ReasonTRMMError       = "trmm_error"
	ReasonTRMMAnswer      = "trmm_answer"
	ReasonCallTimeout     = "call_timeout"
	ReasonDeviceElsewhere = "device_in_other_site"
	ReasonDeviceUnknown   = "device_unknown"
)

// MoveInput chooses the computers to move.
type MoveInput struct {
	ComputerIDs []uuid.UUID `json:"computerIds"`
	// Address is the server address the computers install from: one of this
	// server's; empty is the first.
	Address string `json:"address"`
	// Confirm is the sentence MoveConfirmation gives, sent back exactly.
	Confirm string `json:"confirm"`
}

// ConfirmSite is a site of the computers chosen.
type ConfirmSite struct {
	SiteID           uuid.UUID `json:"siteId"`
	Name             string    `json:"name"`
	OrganizationName string    `json:"organizationName"`
	Computers        int       `json:"computers"`
}

// Confirmation is what the person confirms before a run starts.
type Confirmation struct {
	Sentence  string        `json:"sentence"`
	Computers int           `json:"computers"`
	Sites     []ConfirmSite `json:"sites"`
}

// Move is one install call.
type Move struct {
	ID                 uuid.UUID  `json:"id"`
	ExpectedComputerID uuid.UUID  `json:"expectedComputerId"`
	OrganizationID     uuid.UUID  `json:"organizationId"`
	SiteID             uuid.UUID  `json:"siteId"`
	TRMMAgentID        string     `json:"trmmAgentId"`
	Hostname           string     `json:"hostname"`
	Platform           string     `json:"platform"`
	Outcome            string     `json:"outcome"`
	Reason             string     `json:"reason"`
	Output             string     `json:"output"`
	ExitCode           *int       `json:"exitCode"`
	DeviceID           *uuid.UUID `json:"deviceId"`
	TokenID            uuid.UUID  `json:"tokenId"`
	BodySHA256         string     `json:"bodySha256"`
	CreatedAt          time.Time  `json:"createdAt"`
	CalledAt           *time.Time `json:"calledAt"`
	FinishedAt         *time.Time `json:"finishedAt"`
}

// Run is one move run.
type Run struct {
	ID       uuid.UUID `json:"id"`
	ImportID uuid.UUID `json:"importId"`
	// State is running while a computer is left to call, else ended.
	State string `json:"state"`
	// EndReason, once ended: finished, stopped, key_expired, key_refused or
	// server_stopped.
	EndReason string `json:"endReason"`
	// KeyHeld says this server holds the key for the run now, until KeyUntil.
	KeyHeld  bool       `json:"keyHeld"`
	KeyUntil *time.Time `json:"keyUntil"`
	// NeedsKey: the run ended with computers not called because the key was
	// gone; send it again to move them.
	NeedsKey bool           `json:"needsKey"`
	Counts   map[string]int `json:"counts"`
	Moves    []Move         `json:"moves"`
}

type runToken struct {
	id     uuid.UUID
	secret string
}

type moveRow struct {
	id, computer, org, site uuid.UUID
	agentID, hostname       string
	monType                 string
}

// run is a move run while this server works on it. The key lives here and
// nowhere else, and is dropped when the run ends or is stopped.
type run struct {
	id, importID uuid.UUID
	caller       access.Caller
	address      Address
	trmmAddress  string
	pin          string
	allowed      map[int64]bool
	tokens       map[uuid.UUID]runToken
	moves        []moveRow
	keyUntil     time.Time
	cancel       context.CancelFunc
	done         chan struct{}

	mu     sync.Mutex
	key    string
	reason string
}

// stop drops the key and keeps the first reason the run stops for.
func (r *run) stop(reason string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.key = ""
	if r.reason == "" {
		r.reason = reason
	}
}

func (r *run) stopReason() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.reason
}

func (r *run) keyHeld() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.key != ""
}

// client is a client with the run's key, or nil once the key is dropped.
func (r *run) client(s *Service) *Client {
	r.mu.Lock()
	key := r.key
	r.mu.Unlock()
	if key == "" {
		return nil
	}
	cl, err := s.client(r.trmmAddress, r.pin, key)
	if err != nil {
		return nil
	}
	return cl
}

func (s *Service) liveRuns() []uuid.UUID {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]uuid.UUID, 0, len(s.runs))
	for id := range s.runs {
		out = append(out, id)
	}
	return out
}

func (s *Service) liveRun(id uuid.UUID) *run {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.runs[id]
}

func (s *Service) stopAll(reason string) {
	s.mu.Lock()
	rs := make([]*run, 0, len(s.runs))
	for _, r := range s.runs {
		rs = append(rs, r)
	}
	s.mu.Unlock()
	for _, r := range rs {
		r.stop(reason)
		r.cancel()
	}
	for _, r := range rs {
		<-r.done
	}
}

type selected struct {
	id, org, site     uuid.UUID
	agentID, hostname string
	plat, monType     string
	siteName, orgName string
}

// selection checks the computers chosen and writes the sentence to confirm.
func (s *Service) selection(ctx context.Context, c access.Caller, imp *Import, ids []uuid.UUID) ([]selected, *Confirmation, error) {
	uniq := []uuid.UUID{}
	dup := map[uuid.UUID]bool{}
	for _, id := range ids {
		if !dup[id] {
			dup[id] = true
			uniq = append(uniq, id)
		}
	}
	if len(uniq) == 0 {
		return nil, nil, apperr.Invalid("computerIds", "Choose the computers to move.")
	}
	if len(uniq) > MaxComputers {
		return nil, nil, apperr.Invalid("computerIds", fmt.Sprintf("Choose at most %d computers for one run.", MaxComputers))
	}
	allowed := map[int64]bool{}
	for _, cs := range imp.Sites {
		allowed[cs.ID] = true
	}
	var out []selected
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT e.id, e.organization_id, e.site_id, e.trmm_agent_id, e.hostname, e.plat, e.monitoring_type, e.sort, e.state,
				e.gone_at IS NOT NULL, e.trmm_site_id, s.name, o.name,
				EXISTS (SELECT 1 FROM trmm_moves m WHERE m.expected_computer_id = e.id AND m.outcome IN ('queued', 'calling'))
			FROM trmm_expected_computers e JOIN sites s ON s.id = e.site_id JOIN organizations o ON o.id = e.organization_id
			WHERE e.id = ANY ($1) AND e.address = $2`, uniq, imp.Address)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var x selected
			var sortName, state string
			var gone, open bool
			var trmmSite int64
			if err := rows.Scan(&x.id, &x.org, &x.site, &x.agentID, &x.hostname, &x.plat, &x.monType, &sortName, &state, &gone, &trmmSite,
				&x.siteName, &x.orgName, &open); err != nil {
				return err
			}
			switch {
			case !allowed[trmmSite]:
				return apperr.Invalid("computerIds", x.hostname+" is not in one of this import's sites.")
			case Sort(sortName) != SortCanMove && Sort(sortName) != SortOffline:
				return apperr.Invalid("computerIds", x.hostname+" is not one that can move.")
			case state == "moved" || state == "cannot_move":
				return apperr.Invalid("computerIds", x.hostname+" has moved already, or cannot move.")
			case gone:
				return apperr.Invalid("computerIds", x.hostname+" is gone from TacticalRMM.")
			case open:
				return apperr.Conflict("trmm_move_running", x.hostname+" is being moved by a run already.")
			}
			out = append(out, x)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, nil, err
	}
	if len(out) != len(uniq) {
		return nil, nil, apperr.Invalid("computerIds", "One of the computers chosen is not one of this import's.")
	}
	sort.Slice(out, func(i, j int) bool { return strings.ToLower(out[i].hostname) < strings.ToLower(out[j].hostname) })
	return out, confirmation(out), nil
}

// confirmation writes the sentence: "Install EasyRMM's agent on 12 computers
// in Main Office through TacticalRMM. Their TRMM agent stays."
func confirmation(sel []selected) *Confirmation {
	bySite := map[uuid.UUID]*ConfirmSite{}
	names := map[string]int{}
	for _, x := range sel {
		cs := bySite[x.site]
		if cs == nil {
			cs = &ConfirmSite{SiteID: x.site, Name: x.siteName, OrganizationName: x.orgName}
			bySite[x.site] = cs
			names[strings.ToLower(x.siteName)]++
		}
		cs.Computers++
	}
	conf := &Confirmation{Computers: len(sel), Sites: []ConfirmSite{}}
	for _, cs := range bySite {
		conf.Sites = append(conf.Sites, *cs)
	}
	sort.Slice(conf.Sites, func(i, j int) bool {
		a, b := conf.Sites[i], conf.Sites[j]
		if !strings.EqualFold(a.Name, b.Name) {
			return strings.ToLower(a.Name) < strings.ToLower(b.Name)
		}
		return strings.ToLower(a.OrganizationName) < strings.ToLower(b.OrganizationName)
	})
	shown := make([]string, 0, len(conf.Sites))
	for _, cs := range conf.Sites {
		n := cs.Name
		if names[strings.ToLower(cs.Name)] > 1 {
			n += " (" + cs.OrganizationName + ")"
		}
		shown = append(shown, n)
	}
	list := shown[0]
	if len(shown) > 1 {
		list = strings.Join(shown[:len(shown)-1], ", ") + " and " + shown[len(shown)-1]
	}
	conf.Sentence = fmt.Sprintf("Install EasyRMM's agent on %s in %s through TacticalRMM. Their TRMM agent stays.",
		plural(len(sel), "computer", "computers"), list)
	return conf
}

// MoveConfirmation gives the sentence the person confirms for these
// computers.
func (s *Service) MoveConfirmation(ctx context.Context, c access.Caller, importID uuid.UUID, ids []uuid.UUID) (*Confirmation, error) {
	imp, err := s.GetImport(ctx, c, importID)
	if err != nil {
		return nil, err
	}
	_, conf, err := s.selection(ctx, c, imp, ids)
	return conf, err
}

func (s *Service) pickAddress(want string) (Address, error) {
	s.mu.Lock()
	f := s.addresses
	s.mu.Unlock()
	var list []Address
	if f != nil {
		list = f()
	}
	if len(list) == 0 {
		return Address{}, apperr.Unavailable("trmm_no_address", "This server has no address computers can install its agent from.")
	}
	if want == "" {
		return list[0], nil
	}
	for _, a := range list {
		if strings.TrimSuffix(a.URL, "/") == strings.TrimSuffix(strings.TrimSpace(want), "/") {
			return a, nil
		}
	}
	return Address{}, apperr.Invalid("address", "Choose one of this server's addresses.")
}

// StartMove starts a run: it makes the run's tokens, records every call it
// will make, and makes them in the background with the key, which it holds
// for at most KeyLife.
func (s *Service) StartMove(ctx context.Context, c access.Caller, importID uuid.UUID, in MoveInput, key string) (*Run, error) {
	imp, err := s.GetImport(ctx, c, importID)
	if err != nil {
		return nil, err
	}
	if err := CheckKey(key); err != nil {
		return nil, err
	}
	if imp.ActiveRunID != nil {
		return nil, apperr.Conflict("trmm_move_running", "Computers of this import are being moved already. Wait for that run to end, or stop it.")
	}
	sel, conf, err := s.selection(ctx, c, imp, in.ComputerIDs)
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(in.Confirm) != conf.Sentence {
		return nil, apperr.Invalid("confirm", "Confirm by sending exactly: "+conf.Sentence)
	}
	addr, err := s.pickAddress(in.Address)
	if err != nil {
		return nil, err
	}
	cl, err := s.client(imp.Address, imp.pin, key)
	if err != nil {
		return nil, err
	}
	di, err := cl.DashInfo(ctx)
	if err != nil {
		return nil, err
	}
	if err := CheckVersion(string(di.Version)); err != nil {
		return nil, err
	}
	perSite := map[uuid.UUID]int{}
	platforms := map[uuid.UUID]map[string]bool{}
	for _, x := range sel {
		perSite[x.site]++
		if platforms[x.site] == nil {
			platforms[x.site] = map[string]bool{}
		}
		if strings.EqualFold(strings.TrimSpace(x.plat), PlatformLinux) {
			platforms[x.site][PlatformLinux] = true
		} else {
			platforms[x.site][PlatformWindows] = true
		}
	}
	tokens := map[uuid.UUID]runToken{}
	revokeAll := func() {
		for _, t := range tokens {
			if _, err := s.tokens.RevokeToken(context.WithoutCancel(ctx), c, t.id); err != nil {
				s.log.Warn("trmmimport: revoking a token of a run that did not start failed", "token_id", t.id, "error", err)
			}
		}
	}
	name := "TacticalRMM import " + s.now().UTC().Format("2006-01-02 15:04")
	sites := make([]uuid.UUID, 0, len(perSite))
	for site := range perSite {
		sites = append(sites, site)
	}
	sort.Slice(sites, func(i, j int) bool { return sites[i].String() < sites[j].String() })
	shas := map[string]map[string]string{}
	tokenIDs := []string{}
	for _, site := range sites {
		id, secret, err := s.tokens.CreateImportToken(ctx, c, site, name, perSite[site], TokenLife)
		if err != nil {
			revokeAll()
			return nil, err
		}
		tokens[site] = runToken{id: id, secret: secret}
		tokenIDs = append(tokenIDs, id.String())
		shas[site.String()] = map[string]string{}
		for p := range platforms[site] {
			_, body, err := InstallerBody(p, addr, secret)
			if err != nil {
				revokeAll()
				return nil, apperr.Unavailable("trmm_installer", "EasyRMM cannot write its installer for the address "+addr.URL+".")
			}
			shas[site.String()][p] = BodySHA256(body)
		}
	}
	runID := uuid.New()
	moves := make([]moveRow, 0, len(sel))
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		for _, x := range sel {
			var id uuid.UUID
			if err := tx.QueryRow(ctx, `INSERT INTO trmm_moves (run_id, import_id, organization_id, site_id, expected_computer_id, trmm_agent_id,
					hostname, token_id, started_by, heartbeat_at)
				VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) RETURNING id`,
				runID, importID, x.org, x.site, x.id, x.agentID, x.hostname, tokens[x.site].id, userID(c), s.now()).Scan(&id); err != nil {
				return err
			}
			moves = append(moves, moveRow{id: id, computer: x.id, org: x.org, site: x.site, agentID: x.agentID, hostname: x.hostname, monType: x.monType})
		}
		siteIDs := make([]string, 0, len(sites))
		for _, site := range sites {
			siteIDs = append(siteIDs, site.String())
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionMove, Outcome: audit.Success, TargetType: "trmm_import",
			TargetID: importID.String(), Details: map[string]any{"runId": runID.String(), "address": imp.Address, "installFrom": addr.URL,
				"sites": siteIDs, "computers": len(sel), "installerSha256": shas, "tokenIds": tokenIDs}})
	})
	if database.IsUniqueViolation(err) {
		revokeAll()
		return nil, apperr.Conflict("trmm_move_running", "One of these computers is being moved by another run.")
	}
	if err != nil {
		revokeAll()
		return nil, err
	}
	allowed := map[int64]bool{}
	for _, id := range imp.siteIDs() {
		allowed[id] = true
	}
	s.mu.Lock()
	base := s.base
	s.mu.Unlock()
	rctx, cancel := context.WithTimeout(base, s.keyLife)
	r := &run{id: runID, importID: importID, caller: c, address: addr, trmmAddress: imp.Address, pin: imp.pin, allowed: allowed,
		tokens: tokens, moves: moves, keyUntil: s.now().Add(s.keyLife), cancel: cancel, done: make(chan struct{}), key: key}
	s.mu.Lock()
	s.runs[runID] = r
	s.mu.Unlock()
	go s.work(rctx, r)
	return s.GetRun(ctx, c, importID, runID)
}

// work makes the run's calls, Parallel at once, then ends the run.
func (s *Service) work(ctx context.Context, r *run) {
	defer close(r.done)
	beat, stopBeat := context.WithCancel(context.WithoutCancel(ctx))
	go func() {
		t := time.NewTicker(s.heartbeat)
		defer t.Stop()
		for {
			select {
			case <-beat.Done():
				return
			case <-t.C:
				_ = s.db.InTx(beat, database.System, func(tx pgx.Tx) error {
					_, err := tx.Exec(beat, `UPDATE trmm_moves SET heartbeat_at = $2 WHERE run_id = $1 AND outcome IN ('queued', 'calling')`, r.id, s.now())
					return err
				})
			}
		}
	}()
	sem := make(chan struct{}, s.parallel)
	var wg sync.WaitGroup
loop:
	for _, m := range r.moves {
		select {
		case sem <- struct{}{}:
		case <-ctx.Done():
			break loop
		}
		if r.stopReason() != "" || ctx.Err() != nil {
			<-sem
			break
		}
		wg.Go(func() {
			defer func() { <-sem }()
			s.moveOne(ctx, r, m)
		})
	}
	wg.Wait()
	stopBeat()
	s.finish(ctx, r)
}

// finish ends a run: what was not called is not started, the tokens are
// revoked, the key is dropped and matching runs once.
func (s *Service) finish(ctx context.Context, r *run) {
	reason := r.stopReason()
	switch {
	case reason != "":
	case errors.Is(ctx.Err(), context.DeadlineExceeded):
		reason = ReasonKeyExpired
	case ctx.Err() != nil:
		reason = ReasonServerStopped
	}
	r.stop(ReasonStopped)
	r.cancel()
	dctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), time.Minute)
	defer cancel()
	if reason == "" {
		reason = ReasonStopped
	}
	if err := s.endQueued(dctx, r.caller, r.id, reason); err != nil {
		s.log.Error("trmmimport: ending a run's calls failed", "run_id", r.id, "error", err)
	}
	for _, t := range r.tokens {
		if _, err := s.tokens.RevokeToken(dctx, r.caller, t.id); err != nil {
			s.log.Error("trmmimport: revoking a run's token failed; it expires within a day", "run_id", r.id, "token_id", t.id, "error", err)
		}
	}
	if err := s.Match(dctx, r.caller, r.importID); err != nil {
		s.log.Warn("trmmimport: matching after a run failed", "run_id", r.id, "error", err)
	}
	s.mu.Lock()
	delete(s.runs, r.id)
	s.mu.Unlock()
}

// endQueued marks the run's calls not made as not started.
func (s *Service) endQueued(ctx context.Context, c access.Caller, runID uuid.UUID, reason string) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `UPDATE trmm_moves SET outcome = CASE outcome WHEN 'queued' THEN 'not_started' ELSE 'no_answer' END,
				reason = $2, finished_at = $3
			WHERE run_id = $1 AND outcome IN ('queued', 'calling')
			RETURNING expected_computer_id, organization_id, site_id, trmm_agent_id, hostname, outcome`, runID, reason, s.now())
		if err != nil {
			return err
		}
		type ended struct {
			ec, org, site        uuid.UUID
			agent, host, outcome string
		}
		var all []ended
		for rows.Next() {
			var e ended
			if err := rows.Scan(&e.ec, &e.org, &e.site, &e.agent, &e.host, &e.outcome); err != nil {
				rows.Close()
				return err
			}
			all = append(all, e)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, e := range all {
			if err := s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionMoveComputer, Outcome: audit.Failure,
				OrganizationID: e.org, SiteID: e.site, TargetType: "trmm_expected_computer", TargetID: e.ec.String(),
				Details: map[string]any{"runId": runID.String(), "trmmAgentId": e.agent, "hostname": e.host, "outcome": e.outcome, "reason": reason}}); err != nil {
				return err
			}
		}
		return nil
	})
}

// moveResult is how one call ended.
type moveResult struct {
	outcome, reason string
	output          string
	exit            *int
	device          *uuid.UUID
	state           string
	patched         *bool
	status          string
	platform        string
	bodySHA         string
}

// moveOne makes one computer's call: claim it, read its detail, decide, send
// the installer, keep the answer.
func (s *Service) moveOne(ctx context.Context, r *run, m moveRow) {
	dctx := context.WithoutCancel(ctx)
	claimed := false
	err := s.db.InTx(dctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(dctx, `UPDATE trmm_moves SET outcome = 'calling', called_at = $2, heartbeat_at = $2 WHERE id = $1 AND outcome = 'queued'`, m.id, s.now())
		claimed = err == nil && tag.RowsAffected() == 1
		return err
	})
	if err != nil || !claimed {
		return // stopped, or ended by another server
	}
	res := s.call(ctx, r, m)
	if res.reason == ReasonKeyRefused {
		r.stop(ReasonKeyRefused)
	}
	if err := s.endMove(dctx, r, m, res); err != nil {
		s.log.Error("trmmimport: recording a move failed", "run_id", r.id, "computer", m.computer, "error", err)
	}
}

// callError sorts an error of a call to TRMM.
func callError(ctx context.Context, err error) (outcome, reason string) {
	switch {
	case isCode(err, CodeKeyRefused):
		return OutcomeError, ReasonKeyRefused
	case isCode(err, CodeNotFound):
		return OutcomeRefused, ReasonGoneFromTRMM
	case errors.Is(ctx.Err(), context.DeadlineExceeded):
		return OutcomeNoAnswer, ReasonKeyExpired
	case ctx.Err() != nil:
		return OutcomeNoAnswer, ReasonStopped
	case isCode(err, CodeUnreachable):
		if strings.Contains(err.Error(), "did not answer in time") {
			return OutcomeNoAnswer, ReasonCallTimeout
		}
		return OutcomeUnreachable, ReasonTRMMUnreachable
	}
	return OutcomeError, ReasonTRMMError
}

func (s *Service) call(ctx context.Context, r *run, m moveRow) moveResult {
	cl := r.client(s)
	if cl == nil || r.stopReason() != "" {
		reason := r.stopReason()
		if reason == "" {
			reason = ReasonStopped
		}
		return moveResult{outcome: OutcomeNotStarted, reason: reason}
	}
	det, err := cl.Agent(ctx, m.agentID)
	if err != nil {
		o, why := callError(ctx, err)
		res := moveResult{outcome: o, reason: why, output: errText(err)}
		if o == OutcomeUnreachable || o == OutcomeNoAnswer {
			res.state = "unreachable"
		}
		return res
	}
	res := moveResult{status: cleanText(strings.ToLower(string(det.Status)), 40)}
	if det.PatchPolicy != nil {
		p := det.PatchPolicy.Approves()
		res.patched = &p
	}
	platform, _, _ := Movable(string(det.Plat), string(det.Goarch), string(det.OperatingSystem))
	switch {
	case string(det.AgentID) != "" && string(det.AgentID) != m.agentID:
		res.outcome, res.reason = OutcomeRefused, ReasonGoneFromTRMM
		return res
	case !r.allowed[int64(det.SiteID)]:
		res.outcome, res.reason = OutcomeRefused, ReasonMovedSite
		return res
	case res.status != "online":
		res.outcome, res.reason, res.state = OutcomeRefused, ReasonNotOnline, "unreachable"
		return res
	case platform == "":
		res.outcome, res.reason, res.state = OutcomeRefused, ReasonPlatform, "cannot_move"
		return res
	}
	tok := r.tokens[m.site]
	shell, body, err := InstallerBody(platform, r.address, tok.secret)
	if err != nil {
		res.outcome, res.reason = OutcomeError, ReasonTRMMError
		return res
	}
	res.platform, res.bodySHA = platform, BodySHA256(body)
	if r.stopReason() != "" {
		res.outcome, res.reason = OutcomeNotStarted, r.stopReason()
		return res
	}
	if err := s.db.InTx(context.WithoutCancel(ctx), database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE trmm_moves SET platform = $2, body_sha256 = $3 WHERE id = $1`, m.id, platform, res.bodySHA)
		return err
	}); err != nil {
		res.outcome, res.reason = OutcomeError, ReasonTRMMError
		return res
	}
	ans, err := cl.RunScript(ctx, m.agentID, shell, body)
	if err != nil {
		res.outcome, res.reason = callError(ctx, err)
		res.output = errText(err)
		if res.outcome == OutcomeUnreachable || res.reason == ReasonCallTimeout {
			res.state = "unreachable"
		}
		if res.reason == ReasonGoneFromTRMM {
			res.outcome = OutcomeError
		}
		return res
	}
	text := answerText(ans)
	res.output = cutOutput(redact(text, cl.key, tok.secret), MaxOutput)
	switch {
	case ans.Word == "timeout":
		res.outcome, res.reason, res.state = OutcomeNoAnswer, ReasonTRMMTimeout, "unreachable"
	case ans.Word == "natsdown":
		res.outcome, res.reason, res.state = OutcomeUnreachable, ReasonNATSDown, "unreachable"
	case ans.Word != "":
		res.outcome, res.reason = OutcomeError, ReasonTRMMAnswer
	case !ans.HasCode:
		res.outcome, res.reason = OutcomeError, ReasonTRMMAnswer
	default:
		code := int(ans.Retcode)
		res.exit = &code
		res.outcome = OutcomeFailed
		if code == 0 {
			res.outcome = OutcomeInstalled
		}
	}
	if e, ok := ParseEnrolled(text); ok && res.exit != nil {
		if e.Already {
			res.outcome = OutcomeAlready
		}
		id := e.Device
		res.device = &id
	}
	return res
}

func errText(err error) string {
	if ae, ok := apperr.As(err); ok {
		return ae.Message
	}
	return "The call could not be made."
}

// endMove records how a call ended, links the device the installer named
// when it is in the computer's site, and audits it.
func (s *Service) endMove(ctx context.Context, r *run, m moveRow, res moveResult) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var linked *uuid.UUID
		if res.device != nil {
			var site uuid.UUID
			err := tx.QueryRow(ctx, `SELECT site_id FROM devices WHERE id = $1`, *res.device).Scan(&site)
			switch {
			case errors.Is(err, pgx.ErrNoRows):
				res.reason = ReasonDeviceUnknown
			case err != nil:
				return err
			case site != m.site:
				// Nothing is guessed across sites.
				res.reason = ReasonDeviceElsewhere
			default:
				tag, err := tx.Exec(ctx, `UPDATE trmm_expected_computers SET state = 'moved', device_id = $2, matched_by = 'installer', matched_at = $3,
						candidate_device_id = NULL, candidate_reason = ''
					WHERE id = $1 AND state <> 'moved'
					  AND NOT EXISTS (SELECT 1 FROM trmm_expected_computers o WHERE o.device_id = $2 AND o.id <> $1)`, m.computer, *res.device, s.now())
				if err != nil {
					return err
				}
				if tag.RowsAffected() == 1 {
					linked = res.device
					if err := setRole(ctx, tx, *res.device, m.monType, userID(r.caller)); err != nil {
						return err
					}
				}
			}
		}
		if res.reason == ReasonDeviceUnknown || res.reason == ReasonDeviceElsewhere {
			res.device = nil
		}
		if _, err := tx.Exec(ctx, `UPDATE trmm_moves SET outcome = $2, reason = $3, output = $4, exit_code = $5, device_id = $6, finished_at = $7,
				platform = CASE WHEN $8 = '' THEN platform ELSE $8 END, body_sha256 = CASE WHEN $9 = '' THEN body_sha256 ELSE $9 END
			WHERE id = $1`, m.id, res.outcome, res.reason, res.output, res.exit, res.device, s.now(), res.platform, res.bodySHA); err != nil {
			return err
		}
		if linked == nil && res.state != "" {
			if _, err := tx.Exec(ctx, `UPDATE trmm_expected_computers SET state = $2 WHERE id = $1 AND state <> 'moved'`, m.computer, res.state); err != nil {
				return err
			}
		} else if linked == nil && (res.outcome == OutcomeInstalled || res.outcome == OutcomeAlready || res.outcome == OutcomeFailed) {
			if _, err := tx.Exec(ctx, `UPDATE trmm_expected_computers SET state = 'waiting' WHERE id = $1 AND state = 'unreachable'`, m.computer); err != nil {
				return err
			}
		}
		if res.status != "" || res.patched != nil {
			if _, err := tx.Exec(ctx, `UPDATE trmm_expected_computers SET trmm_status = CASE WHEN $2 = '' THEN trmm_status ELSE $2 END,
					patched_by_trmm = coalesce($3, patched_by_trmm), patch_policy_read_at = CASE WHEN $3::boolean IS NULL THEN patch_policy_read_at ELSE $4 END
				WHERE id = $1`, m.computer, res.status, res.patched, s.now()); err != nil {
				return err
			}
		}
		outcome := audit.Success
		switch res.outcome {
		case OutcomeInstalled, OutcomeAlready:
		case OutcomeRefused, OutcomeNotStarted:
			outcome = audit.Denied
		default:
			outcome = audit.Failure
		}
		d := map[string]any{"runId": r.id.String(), "trmmAgentId": m.agentID, "hostname": m.hostname, "outcome": res.outcome, "reason": res.reason}
		if res.exit != nil {
			d["exitCode"] = *res.exit
		}
		if res.bodySHA != "" {
			d["installerSha256"] = res.bodySHA
		}
		if res.device != nil {
			d["deviceId"] = res.device.String()
		}
		if linked != nil {
			d["linked"] = true
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: r.caller.Actor, Action: ActionMoveComputer, Outcome: outcome,
			OrganizationID: m.org, SiteID: m.site, TargetType: "trmm_expected_computer", TargetID: m.computer.String(), Details: d})
	})
}

// GetRun returns a run with its calls.
func (s *Service) GetRun(ctx context.Context, c access.Caller, importID, runID uuid.UUID) (*Run, error) {
	if err := requireSuper(c); err != nil {
		return nil, err
	}
	out := &Run{ID: runID, ImportID: importID, Counts: map[string]int{}, Moves: []Move{}}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, expected_computer_id, organization_id, site_id, trmm_agent_id, hostname, platform, outcome, reason, output,
				exit_code, device_id, token_id, body_sha256, created_at, called_at, finished_at
			FROM trmm_moves WHERE run_id = $1 AND import_id = $2 ORDER BY lower(hostname), id`, runID, importID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var m Move
			if err := rows.Scan(&m.ID, &m.ExpectedComputerID, &m.OrganizationID, &m.SiteID, &m.TRMMAgentID, &m.Hostname, &m.Platform, &m.Outcome,
				&m.Reason, &m.Output, &m.ExitCode, &m.DeviceID, &m.TokenID, &m.BodySHA256, &m.CreatedAt, &m.CalledAt, &m.FinishedAt); err != nil {
				return err
			}
			out.Moves = append(out.Moves, m)
			out.Counts[m.Outcome]++
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	if len(out.Moves) == 0 {
		return nil, apperr.NotFound()
	}
	out.State = "ended"
	if out.Counts[OutcomeQueued]+out.Counts[OutcomeCalling] > 0 {
		out.State = "running"
	}
	if r := s.liveRun(runID); r != nil && r.keyHeld() {
		out.KeyHeld = true
		until := r.keyUntil
		out.KeyUntil = &until
	}
	if out.State == "ended" {
		out.EndReason = "finished"
		rank := map[string]int{ReasonStopped: 1, ReasonServerStopped: 2, ReasonKeyExpired: 3, ReasonKeyRefused: 4}
		for _, m := range out.Moves {
			if (m.Outcome == OutcomeNotStarted || m.Outcome == OutcomeNoAnswer) && rank[m.Reason] > rank[out.EndReason] {
				out.EndReason = m.Reason
			}
			if m.Outcome == OutcomeNotStarted && (m.Reason == ReasonKeyExpired || m.Reason == ReasonKeyRefused || m.Reason == ReasonServerStopped) {
				out.NeedsKey = true
			}
		}
	}
	return out, nil
}

// StopMove stops a run: no further computer is called, the key is dropped at
// once, and the run ends (its tokens revoked) when the calls under way have
// answered.
func (s *Service) StopMove(ctx context.Context, c access.Caller, importID, runID uuid.UUID) (*Run, error) {
	if _, err := s.GetRun(ctx, c, importID, runID); err != nil {
		return nil, err
	}
	var stopped int64
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE trmm_moves SET outcome = 'not_started', reason = 'stopped', finished_at = $2
			WHERE run_id = $1 AND outcome = 'queued'`, runID, s.now())
		if err != nil {
			return err
		}
		stopped = tag.RowsAffected()
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionMoveStop, Outcome: audit.Success, TargetType: "trmm_import",
			TargetID: importID.String(), Details: map[string]any{"runId": runID.String(), "notStarted": stopped}})
	})
	if err != nil {
		return nil, err
	}
	if r := s.liveRun(runID); r != nil {
		r.stop(ReasonStopped)
	}
	return s.GetRun(ctx, c, importID, runID)
}
