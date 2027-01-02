package quickassist

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/netip"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/qaticket"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/easypatch"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Session states.
const (
	SessionRequested = "requested"
	SessionActive    = "active"
	SessionDeclined  = "declined"
	SessionEnded     = "ended"
	SessionLost      = "lost"
	SessionConverted = "converted"
	// SessionMesh is the event for a change of the session's MeshAgent connection.
	SessionMesh = "mesh"
)

// Timings and limits (ADR-0080). MaxSessionLife, WaitingCap and Retention are
// the defaults of settings that LoadSettings reads.
const (
	RequestWait     = 10 * time.Minute
	MaxSessionLife  = 8 * time.Hour
	LostAfter       = 10 * time.Minute
	CleanupWait     = 10 * time.Minute
	WaitingCap      = 20
	MaxCodeFailures = 3
	Retention       = 30 * 24 * time.Hour
	// HeartbeatSeconds is how often a runner asks about its session.
	HeartbeatSeconds = 20
	maxReport        = 16 * 1024
)

// ErrTicket is a ticket the server does not accept; the answer is the
// same for every reason.
var ErrTicket = errors.New("quickassist: the ticket is not accepted")

var codePattern = regexp.MustCompile(`^[0-9]{6}$`)

// Facts are what the runner reports about its computer.
type Facts struct {
	Hostname string `json:"hostname"`
	OS       string `json:"os"`
	Platform string `json:"platform"`
	Version  string `json:"version"`
	Arch     string `json:"arch"`
	Elevated bool   `json:"elevated"`
}

// EnrollRequest is a runner's request to start a session. Code is the six
// digits its window shows; Consent is the user's click on Allow.
type EnrollRequest struct {
	Ticket    string `json:"ticket"` // base64 of the trailer
	PublicKey string `json:"publicKey"`
	Code      string `json:"code"`
	Consent   bool   `json:"consent"`
	Facts     Facts  `json:"facts"`
}

// EnrollResult is the answer to a runner.
type EnrollResult struct {
	DeviceID  string `json:"deviceId"`
	SessionID string `json:"sessionId"`
	// JobKey is the key that signs what the server serves the runner, such
	// as MeshAgent, so the runner can check it.
	JobKey           string `json:"jobKey"`
	HeartbeatSeconds int    `json:"heartbeatSeconds"`
	Organization     string `json:"organization"`
}

func codeHash(session uuid.UUID, code string) []byte {
	h := sha256.Sum256(append(session[:], code...))
	return h[:]
}

func clean(s string, n int) string {
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return -1
		}
		return r
	}, s)
	if len(s) > n {
		s = s[:n]
		for !utf8.ValidString(s) {
			s = s[:len(s)-1]
		}
	}
	return s
}

// Enroll starts a session from a runner's ticket. The server believes
// nothing about consent beyond recording it: no remote control is allowed
// until a technician accepts.
func (s *Service) Enroll(ctx context.Context, ip netip.Addr, req EnrollRequest) (*EnrollResult, error) {
	if !s.enrolls.Allow(auth.LimitKey(ip)) {
		return nil, ErrRateLimited
	}
	raw, err := base64.StdEncoding.DecodeString(req.Ticket)
	if err != nil {
		return nil, ErrTicket
	}
	var tk qaticket.Ticket
	err = qaticket.ErrNoTrailer
	for _, pub := range s.verifyKeys() {
		if tk, err = qaticket.Parse(bytes.NewReader(raw), int64(len(raw)), pub, s.now()); err == nil {
			break
		}
	}
	if err != nil || tk.Server != s.publicURL {
		return nil, ErrTicket
	}
	linkID, err := uuid.Parse(tk.Link)
	if err != nil {
		return nil, ErrTicket
	}
	key, err := base64.StdEncoding.DecodeString(req.PublicKey)
	if err != nil || len(key) != ed25519.PublicKeySize {
		return nil, apperr.Invalid("publicKey", "Send a base64 Ed25519 public key.")
	}
	if !codePattern.MatchString(req.Code) || !req.Consent {
		return nil, apperr.Invalid("code", "Send the six-digit code and the user's consent.")
	}
	f := req.Facts
	f.Hostname = clean(f.Hostname, 255)
	if f.Hostname == "" {
		f.Hostname = "unknown"
	}
	switch f.Platform {
	case "windows", "linux", "macos":
	default:
		f.Platform = "other"
	}
	f.OS, f.Version, f.Arch = clean(f.OS, 500), clean(f.Version, 64), clean(f.Arch, 32)

	var res *EnrollResult
	var orgID uuid.UUID
	siteMade := false
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var l linkRow
		var portal bool
		var inFirst, inLast string
		err := tx.QueryRow(ctx, `SELECT l.id, l.organization_id, l.site_id, l.kind, l.name, l.state, l.paused, l.test, l.engine, o.name,
				l.portal, l.intake_first, l.intake_last
			FROM quick_assist_links l JOIN organizations o ON o.id = l.organization_id WHERE l.id = $1 FOR UPDATE OF l`, linkID).
			Scan(&l.ID, &l.OrganizationID, &l.SiteID, &l.Kind, &l.Name, &l.State, &l.Paused, &l.Test, &l.Engine, &l.orgName,
				&portal, &inFirst, &inLast)
		if errors.Is(err, pgx.ErrNoRows) {
			return ErrTicket
		}
		if err != nil {
			return err
		}
		// A one-time link was consumed by the download that made this
		// ticket and starts one session; a permanent link must be live.
		var sessions int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM quick_assist_sessions WHERE link_id = $1`, l.ID).Scan(&sessions); err != nil {
			return err
		}
		ok := !l.Paused && devscope.Allowed(l.OrganizationID)
		if l.Kind == KindOneTime {
			ok = ok && l.State == LinkUsed && sessions == 0
		} else {
			ok = ok && l.State == LinkActive
		}
		if !ok {
			return ErrTicket
		}
		siteID, made, err := s.qaSite(ctx, tx, l.OrganizationID)
		siteMade = made
		if err != nil {
			return err
		}
		lim, err := loadSettingsTx(ctx, tx)
		if err != nil {
			return err
		}
		// The queue is bounded: the oldest unanswered request makes room.
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = 'declined', end_reason = 'evicted', ended_at = now()
			WHERE id IN (SELECT id FROM quick_assist_sessions WHERE organization_id = $1 AND state = 'requested'
				ORDER BY requested_at DESC OFFSET $2)`, l.OrganizationID, lim.WaitingCap-1); err != nil {
			return err
		}
		sid, did := uuid.New(), uuid.New()
		now := s.now()
		_, err = tx.Exec(ctx, `INSERT INTO devices (id, organization_id, site_id, name, hostname, os_description, platform,
				agent_public_key, agent_version, agent_arch, agent_last_seen_at, enrolled_at, quick_assist, origin_session_id)
			VALUES ($1, $2, $3, $4, $4, $5, $6, $7, $8, $9, now(), now(), true, NULL)`,
			did, l.OrganizationID, siteID, f.Hostname, f.OS, f.Platform, key, f.Version, f.Arch)
		if database.IsUniqueViolation(err) {
			return ErrTicket
		}
		if err != nil {
			return err
		}
		engine, note, err := s.resolveEngine(ctx, tx, l.Engine, l.OrganizationID, f.Platform)
		if err != nil {
			return err
		}
		// In the tech-issued code mode (ADR-0145) the runner's code is ignored
		// and no code exists until a technician issues one; otherwise the code
		// the runner's window showed is bound to the session now.
		cft, err := codeFromTechNow(ctx, tx)
		if err != nil {
			return err
		}
		var ch []byte
		if !cft {
			ch = codeHash(sid, req.Code)
		}
		if _, err := tx.Exec(ctx, `INSERT INTO quick_assist_sessions (id, link_id, organization_id, device_id, session_code_hash, code_from_tech, elevated, consent_at, requested_at, source_ip, expires_at, engine, engine_note)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $8, $9, $10, $11, $12)`,
			sid, l.ID, l.OrganizationID, did, ch, cft, f.Elevated, now, ip.String(), now.Add(lim.MaxSessionLength()), engine, note); err != nil {
			return err
		}
		// A portal (Instant Support) request opens a notice, which a
		// notification rule about notices can send to the technicians, so they
		// learn of a break-fix caller without watching the console (ADR-0144).
		// The identity is the caller's own words, named but not trusted.
		if portal && devscope.Allowed(l.OrganizationID) {
			if _, err := tx.Exec(ctx, `INSERT INTO notices (organization_id, kind, subject, site_id, device_id, title, detail)
				VALUES ($1, 'quick_assist_request', $2, $3, $4, left($5, 200), left($6, 1000))
				ON CONFLICT (coalesce(organization_id, '00000000-0000-0000-0000-000000000000'::uuid), kind, subject) WHERE resolved_at IS NULL DO NOTHING`,
				l.OrganizationID, sid.String(), siteID, did,
				"Support request from "+firstNonEmpty(strings.TrimSpace(inFirst+" "+inLast), "a caller"),
				portalNoticeDetail); err != nil {
				return err
			}
		}
		// The runner is given the newest key, and that is the key it is
		// signed for until it reports what it trusts (ADR-0057).
		_, givenPub, givenGen := s.signing()
		if _, err := tx.Exec(ctx, `UPDATE devices SET job_key_given_generation = $2 WHERE id = $1`, did, givenGen); err != nil {
			return err
		}
		orgID = l.OrganizationID
		res = &EnrollResult{JobKey: agentproto.EncodeKey(givenPub), DeviceID: did.String(), SessionID: sid.String(), HeartbeatSeconds: HeartbeatSeconds, Organization: l.orgName}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor:  audit.Actor{Type: audit.ActorAgent, ID: did, Label: f.Hostname, SourceIP: ip},
			Action: ActionRequest, OrganizationID: l.OrganizationID, SiteID: siteID, DeviceID: did,
			TargetType: "quick_assist_session", TargetID: sid.String(), Outcome: audit.Success,
			Details: map[string]any{"linkId": l.ID.String(), "link": l.Name, "elevated": f.Elevated, "platform": f.Platform},
		})
	})
	if err == nil {
		id, _ := uuid.Parse(res.SessionID)
		s.notify(orgID, id, SessionRequested)
		if siteMade && s.siteMade != nil {
			s.siteMade()
		}
	}
	return res, err
}

// qaSite finds or makes the organization's Quick Assist site, and says whether
// it made it.
func (s *Service) qaSite(ctx context.Context, tx pgx.Tx, org uuid.UUID) (uuid.UUID, bool, error) {
	var id uuid.UUID
	err := tx.QueryRow(ctx, `SELECT id FROM sites WHERE organization_id = $1 AND kind = 'quick_assist'`, org).Scan(&id)
	if err == nil {
		return id, false, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, false, err
	}
	err = tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name, kind) VALUES ($1, 'Quick Assist', 'quick_assist')
		ON CONFLICT DO NOTHING RETURNING id`, org).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		// A site of that name that is not ours: pick a name that is free.
		err = tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name, kind) VALUES ($1, 'Quick Assist ' || substr(gen_random_uuid()::text, 1, 8), 'quick_assist')
			ON CONFLICT DO NOTHING RETURNING id`, org).Scan(&id)
		if errors.Is(err, pgx.ErrNoRows) {
			err = tx.QueryRow(ctx, `SELECT id FROM sites WHERE organization_id = $1 AND kind = 'quick_assist'`, org).Scan(&id)
		}
	}
	return id, err == nil, err
}

// RunnerState is a runner's view of its session.
type RunnerState struct {
	State     string `json:"state"`
	EndReason string `json:"endReason,omitempty"`
	// Install is "requested" while the technician asks to keep the agent on
	// this computer; the runner then asks the user (Offer says who offers).
	Install string        `json:"install,omitempty"`
	Offer   *InstallOffer `json:"offer,omitempty"`
	// EasyPatchToken and EasyPatchServer are what the runner's EasyPatch
	// agent enrolls with (ADR-0080 QA6). They are in one answer only, the
	// one after the session became active, and only for an elevated runner
	// of an organization linked to EasyPatch.
	EasyPatchToken  string `json:"easypatchToken,omitempty"`
	EasyPatchServer string `json:"easypatchServer,omitempty"`
	// EndsInSeconds is how long an active session has left before the server
	// ends it, and EndsFor says why that will be: EndMaxLength (its length
	// limit, which the technician can extend once) or EndIdle (no activity).
	// The runner warns its user shortly before (ADR-0080).
	EndsInSeconds int    `json:"endsInSeconds,omitempty"`
	EndsFor       string `json:"endsFor,omitempty"`
	// Engine is the remote-control engine the session uses (ADR-0095).
	Engine string `json:"engine"`
	// AwaitingCode is the tech-issued-code mode (ADR-0145): the session is
	// waiting and a technician has issued the six-digit code, so the runner
	// shows its input box for the caller to type what the technician read them.
	AwaitingCode bool `json:"awaitingCode,omitempty"`
}

// The reasons a running session ends by itself, as EndsFor and end_reason say.
const (
	EndMaxLength = "max_length"
	EndIdle      = "idle"
)

// InstallOffer names what the user is asked to keep on their computer.
type InstallOffer struct {
	Organization string `json:"organization"`
	Site         string `json:"site"`
}

// MaxStatusWait bounds how long a waiting runner's poll is held. It is also
// the longest an accept can go unnoticed where the change is made by another
// server process than the one holding the poll.
const MaxStatusWait = 10 * time.Second

// StatusWait is Status for a runner that waits for the technician: while the
// session is still requested the answer is held until the session changes (the
// accept, a decline, the end) or wait has passed, so the accept reaches the
// runner at once. It shows the runner nothing Status does not.
func (s *Service) StatusWait(ctx context.Context, device uuid.UUID, wait time.Duration) (*RunnerState, error) {
	if wait <= 0 {
		return s.Status(ctx, device)
	}
	var sid, org uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id FROM quick_assist_sessions WHERE device_id = $1`, device).Scan(&sid, &org)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	// Subscribed before the first look, so no change between the two is lost.
	events, cancel := s.Subscribe(org)
	defer cancel()
	st, err := s.Status(ctx, device)
	if err != nil || st.State != SessionRequested {
		return st, err
	}
	timer := time.NewTimer(min(wait, MaxStatusWait))
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-timer.C:
			return s.Status(ctx, device)
		case ev := <-events:
			// A nil session is the sweep, which may have changed any.
			if ev.Session == sid || ev.Session == uuid.Nil {
				return s.Status(ctx, device)
			}
		}
	}
}

// Status answers a runner's poll and marks the session seen. A request
// nobody accepted within RequestWait is declined here too, so the runner
// is told without waiting for the sweep.
func (s *Service) Status(ctx context.Context, device uuid.UUID) (*RunnerState, error) {
	var out RunnerState
	var claim, changed bool
	var sid, sorg, statusID, statusOrg uuid.UUID
	lim, err := s.LoadSettings(ctx)
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var id uuid.UUID
		var requested, expires, active time.Time
		var org uuid.UUID
		var elevated bool
		var epState string
		var cft, codeIssued bool
		err := tx.QueryRow(ctx, `SELECT id, state, end_reason, requested_at, expires_at, install_state, organization_id, elevated, easypatch_state, last_activity_at, engine, code_from_tech, (session_code_hash IS NOT NULL) FROM quick_assist_sessions WHERE device_id = $1 FOR UPDATE`, device).
			Scan(&id, &out.State, &out.EndReason, &requested, &expires, &out.Install, &org, &elevated, &epState, &active, &out.Engine, &cft, &codeIssued)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		statusID, statusOrg = id, org
		now := s.now()
		switch {
		case out.State == SessionRequested && now.Sub(requested) >= RequestWait:
			out.State, out.EndReason = SessionDeclined, "not_accepted"
			changed = true
		case out.State == SessionActive && !now.Before(expires):
			out.State, out.EndReason = SessionEnded, EndMaxLength
			changed = true
		case out.State == SessionActive && now.Sub(active) >= lim.Idle():
			out.State, out.EndReason = SessionEnded, EndIdle
			changed = true
		default:
			out.AwaitingCode = out.State == SessionRequested && cft && codeIssued
			if out.State == SessionActive {
				out.EndsInSeconds, out.EndsFor = int(expires.Sub(now).Seconds()), EndMaxLength
				if left := int(active.Add(lim.Idle()).Sub(now).Seconds()); left < out.EndsInSeconds {
					out.EndsInSeconds, out.EndsFor = left, EndIdle
				}
			}
			if out.Install == "requested" && out.State == SessionActive {
				out.Offer = &InstallOffer{}
				if err := tx.QueryRow(ctx, `SELECT o.name, s.name FROM organizations o, sites s WHERE o.id = $1 AND s.organization_id = o.id AND s.kind = 'quick_assist'`, org).
					Scan(&out.Offer.Organization, &out.Offer.Site); err != nil {
					return err
				}
			} else {
				out.Install = ""
			}
			if _, err := tx.Exec(ctx, `UPDATE devices SET agent_last_seen_at = $2 WHERE id = $1`, device, now); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET last_seen_at = $2 WHERE id = $1 AND state IN ('requested','active')`, id, now); err != nil {
				return err
			}
			// The first answer that says "active" is when the runner learns of the accept.
			if out.State == SessionActive {
				if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET step_times = jsonb_build_object('runnerTold', to_jsonb($2::timestamptz)) || step_times WHERE id = $1`, id, now); err != nil {
					return err
				}
			}
			// The session's EasyPatch token is claimed here, once; it is made
			// after the transaction, since the engine is another service.
			if out.State == SessionActive && elevated && epState == "none" && s.patch != nil && devscope.Allowed(org) {
				claim = true
				sid, sorg = id, org
				_, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET easypatch_state = 'issuing' WHERE id = $1`, id)
				return err
			}
			return nil
		}
		_, err = tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = $2, end_reason = $3, ended_at = $4 WHERE id = $1`, id, out.State, out.EndReason, now)
		return err
	})
	if err == nil && claim {
		s.issuePatchToken(ctx, sid, sorg, &out)
	}
	if err == nil && changed {
		s.notify(statusOrg, statusID, out.State)
	}
	return &out, err
}

// issuePatchToken makes the session's EasyPatch token, which the claim in
// Status allows once. An engine that answers an error leaves the session as
// it was, so the next poll tries again; one with nothing to give (patching
// not set up, the organization not linked) ends the question.
func (s *Service) issuePatchToken(ctx context.Context, session, org uuid.UUID, out *RunnerState) {
	set := func(state string, tok, site *uuid.UUID) {
		_ = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET easypatch_state = $2, easypatch_token_id = $3, easypatch_site_id = $4
				WHERE id = $1 AND easypatch_state = 'issuing'`, session, state, tok, site)
			return err
		})
	}
	var site string
	_ = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT name FROM sites WHERE organization_id = $1 AND kind = 'quick_assist'`, org).Scan(&site)
	})
	if site == "" {
		site = "Quick Assist"
	}
	g, err := s.patch.AdHocToken(ctx, org, site, "Quick Assist session "+session.String())
	switch {
	case err != nil:
		set("none", nil, nil)
	case g == nil:
		set("unavailable", nil, nil)
	default:
		set("issued", &g.TokenID, &g.SiteID)
		out.EasyPatchToken, out.EasyPatchServer = g.Secret, g.Server
	}
}

// removeSessionPatch revokes the EasyPatch token and endpoint a session
// made, best effort and after the transaction as for the MeshAgent node.
func (s *Service) removeSessionPatch(ctx context.Context, tx pgx.Tx, session uuid.UUID) {
	if s.patch == nil {
		return
	}
	var org uuid.UUID
	var tok, site *uuid.UUID
	var host string
	if err := tx.QueryRow(ctx, `SELECT s.organization_id, s.easypatch_token_id, s.easypatch_site_id, coalesce(d.name, '')
		FROM quick_assist_sessions s LEFT JOIN devices d ON d.id = s.device_id
		WHERE s.id = $1 AND s.easypatch_state = 'issued'`, session).Scan(&org, &tok, &site, &host); err != nil || tok == nil || site == nil {
		return
	}
	if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET easypatch_state = 'removed' WHERE id = $1`, session); err != nil {
		return
	}
	t, st := *tok, *site
	go func() {
		c, cancel := context.WithTimeout(context.WithoutCancel(ctx), 60*time.Second)
		defer cancel()
		if err := s.patch.AdHocRemove(c, org, t, st, host); err != nil {
			// Put back so the sweep tries again.
			_ = s.db.InTx(c, database.System, func(tx pgx.Tx) error {
				_, err := tx.Exec(c, `UPDATE quick_assist_sessions SET easypatch_state = 'issued' WHERE id = $1 AND easypatch_state = 'removed'`, session)
				return err
			})
		}
	}()
}

// PatchIssuer is what makes and ends a session's EasyPatch enrollment
// (the EasyPatch service, ADR-0080 QA6).
type PatchIssuer interface {
	AdHocToken(ctx context.Context, org uuid.UUID, siteName, description string) (*easypatch.AdHocGrant, error)
	AdHocRemove(ctx context.Context, org uuid.UUID, tokenID, siteID uuid.UUID, hostname string) error
}

// SetPatchIssuer sets what gives sessions an EasyPatch token and removes
// what they made; the app sets it when patching is on.
func (s *Service) SetPatchIssuer(p PatchIssuer) { s.patch = p }

// Session is what the console shows of a session. The code is never in it.
type Session struct {
	ID           uuid.UUID  `json:"id"`
	LinkID       uuid.UUID  `json:"linkId"`
	LinkName     string     `json:"linkName"`
	Organization uuid.UUID  `json:"organizationId"`
	DeviceID     *uuid.UUID `json:"deviceId"`
	DeviceName   string     `json:"deviceName"`
	Platform     string     `json:"platform"`
	State        string     `json:"state"`
	Elevated     bool       `json:"elevated"`
	Test         bool       `json:"test"`
	RequestedAt  time.Time  `json:"requestedAt"`
	AcceptedBy   *uuid.UUID `json:"acceptedBy"`
	AcceptedAt   *time.Time `json:"acceptedAt"`
	EndedAt      *time.Time `json:"endedAt"`
	EndReason    string     `json:"endReason"`
	LastSeenAt   time.Time  `json:"lastSeenAt"`
	Cleanup      string     `json:"cleanup"`
	SourceIP     string     `json:"sourceIp"`
	// Disconnected says the runner has not been heard from for a while.
	Disconnected bool `json:"disconnected"`
	// MeshDisconnected says the session's MeshAgent was connected and is not now.
	MeshDisconnected bool `json:"meshDisconnected"`
	// ExpiresAt is when the session ends at its length limit; Extended says it was extended once.
	ExpiresAt      time.Time `json:"expiresAt"`
	Extended       bool      `json:"extended"`
	LastActivityAt time.Time `json:"lastActivityAt"`
	// Steps are the times of the steps of the session's start (see the Step
	// constants), for measuring the wait from Allow to a usable session. A
	// step that has not happened, or that the server cannot know, is missing.
	Steps map[string]time.Time `json:"steps"`
	// Engine is the remote-control engine (meshagent or direct). EngineNote
	// says why it is not the one that was chosen, when the runner fell back.
	Engine     string `json:"engine"`
	EngineNote string `json:"engineNote"`
	// Requester is the caller's self-reported identity for a session that began
	// at the Instant Support portal (ADR-0144); nil for an ordinary session.
	Requester *Requester `json:"requester,omitempty"`
	// CodeFromTech is the tech-issued code mode (ADR-0145): the technician
	// reads the six-digit code to the caller, who types it, instead of the
	// other way round. It is the session's snapshot, taken at enrolment. While
	// such a session is still requested and a technician has claimed it
	// (AcceptedBy is set), the console is showing that technician the code and
	// waiting for the caller to type it.
	CodeFromTech bool `json:"codeFromTech"`
}

// Requester is who a break-fix caller said they are, from the portal's form
// (ADR-0145): a first and last name.
type Requester struct {
	First string `json:"first"`
	Last  string `json:"last"`
}

// requesterFrom builds the identity of a portal session; it is nil for a link
// that did not come from the portal.
func requesterFrom(portal bool, first, last string) *Requester {
	if !portal {
		return nil
	}
	return &Requester{First: first, Last: last}
}

// The steps of a session's start. Allowed is the user's click on Allow,
// Enrolled the server hearing of it, Accepted the technician's code. The
// runner sends its own steps as milliseconds (after it heard of the accept,
// or before its report), so the two computers' clocks never meet.
// ConsoleReady is when the holder's console first showed Connect.
const (
	StepAllowed    = "allowed"
	StepEnrolled   = "enrolled"
	StepAccepted   = "accepted"
	StepRunnerTold = "runnerTold"
	// MeshAgent is downloaded while the technician has not accepted yet.
	StepDownloadStarted = "downloadStarted"
	StepDownloadDone    = "downloadDone"
	StepMeshStarted     = "meshStarted"
	StepNodeIDFound     = "nodeIdFound"
	StepNodeIDSeen      = "nodeIdSeen"
	StepNodeOnline      = "nodeOnline"
	StepConsoleReady    = "consoleReady"
	// The Direct engine's steps (ADR-0095): its capture started, and its
	// first picture of the desktop left the computer.
	StepDirectStarted    = "directStarted"
	StepDirectFirstFrame = "directFirstFrame"
)

const sessionCols = `s.id, s.link_id, l.name, s.organization_id, s.device_id, coalesce(d.name, ''), coalesce(d.platform, ''), s.state, s.elevated, l.test,
	s.requested_at, s.accepted_by, s.accepted_at, s.ended_at, s.end_reason, s.last_seen_at, s.cleanup, s.source_ip, s.expires_at, s.extended, s.last_activity_at, s.step_times, s.engine, s.engine_note,
	coalesce(s.state = 'active' AND d.mesh_node_id IS NOT NULL AND NOT d.remote_online AND jsonb_exists(s.step_times, 'nodeOnline'), false),
	l.portal, l.intake_first, l.intake_last, s.code_from_tech`

// withSteps fills a session's Steps from its stored times and its columns.
func (x *Session) withSteps(raw []byte) {
	x.Steps = map[string]time.Time{StepEnrolled: x.RequestedAt}
	var stored map[string]time.Time
	if json.Unmarshal(raw, &stored) == nil {
		for k, v := range stored {
			x.Steps[k] = v
		}
	}
	if x.AcceptedAt != nil {
		x.Steps[StepAccepted] = *x.AcceptedAt
	}
}

const sessionFrom = ` FROM quick_assist_sessions s JOIN quick_assist_links l ON l.id = s.link_id LEFT JOIN devices d ON d.id = s.device_id`

func (s *Service) scanSession(row pgx.Row) (*Session, error) {
	var x Session
	var steps []byte
	var portal bool
	var inFirst, inLast string
	if err := row.Scan(&x.ID, &x.LinkID, &x.LinkName, &x.Organization, &x.DeviceID, &x.DeviceName, &x.Platform, &x.State, &x.Elevated, &x.Test,
		&x.RequestedAt, &x.AcceptedBy, &x.AcceptedAt, &x.EndedAt, &x.EndReason, &x.LastSeenAt, &x.Cleanup, &x.SourceIP, &x.ExpiresAt, &x.Extended, &x.LastActivityAt, &steps, &x.Engine, &x.EngineNote, &x.MeshDisconnected,
		&portal, &inFirst, &inLast, &x.CodeFromTech); err != nil {
		return nil, err
	}
	x.Requester = requesterFrom(portal, inFirst, inLast)
	x.withSteps(steps)
	x.Disconnected = (x.State == SessionActive || x.State == SessionRequested) && s.now().Sub(x.LastSeenAt) > 3*time.Duration(HeartbeatSeconds)*time.Second
	return &x, nil
}

// ListSessions lists an organization's sessions in the given states.
func (s *Service) ListSessions(ctx context.Context, c access.Caller, org uuid.UUID, states []string) ([]*Session, error) {
	if err := c.Require(rbac.PermQAView, rbac.Org(org)); err != nil {
		return nil, err
	}
	out := []*Session{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+sessionCols+sessionFrom+` WHERE s.organization_id = $1 AND s.state = ANY($2) ORDER BY s.requested_at DESC LIMIT 500`, org, states)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			x, err := s.scanSession(rows)
			if err != nil {
				return err
			}
			out = append(out, x)
		}
		return rows.Err()
	})
	return out, err
}

// Waiting counts the requests waiting for acceptance that the caller may see,
// for the navigation's badge: per-organization requests in the organizations
// the caller may view, plus the public-page (Instant Support) requests, which
// belong to no organization, for anyone who may view Quick Assist anywhere. It
// reads under the system scope and applies the permission itself, so the
// org-less Requests queue is counted too (ADR-0144).
func (s *Service) Waiting(ctx context.Context, c access.Caller) (int, error) {
	n := 0
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT organization_id, count(*) FROM quick_assist_sessions
			WHERE state = 'requested' AND requested_at > $1 GROUP BY organization_id`, s.now().Add(-RequestWait))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var org uuid.UUID
			var k int
			if err := rows.Scan(&org, &k); err != nil {
				return err
			}
			if org == RequestsOrg {
				if c.CanAnywhere(rbac.PermQAView) {
					n += k
				}
			} else if c.Can(rbac.PermQAView, rbac.Org(org)) {
				n += k
			}
		}
		return rows.Err()
	})
	return n, err
}

// ListRequests lists the public-page (Instant Support) requests in the given
// states. They belong to no customer organization (they sit in the hidden
// Requests holding org), so anyone who may view Quick Assist anywhere sees the
// whole Requests queue (ADR-0144). It reads under the system scope, since the
// holding organization is in no one's data scope.
func (s *Service) ListRequests(ctx context.Context, c access.Caller, states []string) ([]*Session, error) {
	if !c.CanAnywhere(rbac.PermQAView) {
		return nil, apperr.Forbidden()
	}
	out := []*Session{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+sessionCols+sessionFrom+` WHERE l.portal AND s.state = ANY($1) ORDER BY s.requested_at DESC LIMIT 500`, states)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			x, err := s.scanSession(rows)
			if err != nil {
				return err
			}
			out = append(out, x)
		}
		return rows.Err()
	})
	return out, err
}

// mayAct reports whether the caller may act on this session at perm. An
// ordinary session is gated on its organization; a portal (Instant Support)
// request belongs to no customer organization (it sits in the hidden Requests
// holding org), so it is gated on the permission anywhere — anyone who works
// Quick Assist sees and works the Requests queue (ADR-0144).
func mayAct(c access.Caller, x *Session, perm rbac.Permission) bool {
	if x.Requester != nil {
		return c.CanAnywhere(perm)
	}
	return c.Can(perm, rbac.Org(x.Organization))
}

func (s *Service) loadSession(ctx context.Context, tx pgx.Tx, c access.Caller, id uuid.UUID) (*Session, []byte, error) {
	var hash []byte
	row := tx.QueryRow(ctx, `SELECT `+sessionCols+`, s.session_code_hash`+sessionFrom+` WHERE s.id = $1 FOR UPDATE OF s`, id)
	var x Session
	var steps []byte
	var portal bool
	var inFirst, inLast string
	if err := row.Scan(&x.ID, &x.LinkID, &x.LinkName, &x.Organization, &x.DeviceID, &x.DeviceName, &x.Platform, &x.State, &x.Elevated, &x.Test,
		&x.RequestedAt, &x.AcceptedBy, &x.AcceptedAt, &x.EndedAt, &x.EndReason, &x.LastSeenAt, &x.Cleanup, &x.SourceIP, &x.ExpiresAt, &x.Extended, &x.LastActivityAt, &steps, &x.Engine, &x.EngineNote, &x.MeshDisconnected,
		&portal, &inFirst, &inLast, &x.CodeFromTech, &hash); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil, apperr.NotFound()
		}
		return nil, nil, err
	}
	x.Requester = requesterFrom(portal, inFirst, inLast)
	x.withSteps(steps)
	if !mayAct(c, &x, rbac.PermQAView) {
		return nil, nil, apperr.NotFound()
	}
	return &x, hash, nil
}

func (s *Service) sessionEvent(actor audit.Actor, x *Session, action string, o audit.Outcome, extra map[string]any) audit.Event {
	d := map[string]any{"device": x.DeviceName, "link": x.LinkName}
	for k, v := range extra {
		d[k] = v
	}
	e := audit.Event{Actor: actor, Action: action, OrganizationID: x.Organization, TargetType: "quick_assist_session", TargetID: x.ID.String(), Outcome: o, Details: d}
	if x.DeviceID != nil {
		e.DeviceID = *x.DeviceID
	}
	return e
}

// ErrWrongCode is the answer to a code that does not match; Left is how many
// tries remain.
type ErrWrongCode struct{ Left int }

func (e *ErrWrongCode) Error() string { return "quickassist: that is not the session's code" }

// Accept binds the session to the technician who types the right code.
// Three wrong codes close the request.
func (s *Service) Accept(ctx context.Context, c access.Caller, id uuid.UUID, code string) (*Session, error) {
	var out *Session
	var wrong *ErrWrongCode
	forbidden := false
	var org uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, hash, err := s.loadSession(ctx, tx, c, id)
		if err != nil {
			return err
		}
		org = x.Organization
		if !mayAct(c, x, rbac.PermQASession) {
			return apperr.Forbidden()
		}
		if !devscope.Allowed(x.Organization) {
			return apperr.Forbidden()
		}
		if x.State != SessionRequested || s.now().Sub(x.RequestedAt) >= RequestWait {
			return apperr.Conflict("not_waiting", "This request is no longer waiting.")
		}
		// A tech-issued-code session is not accepted by typing a code
		// (ADR-0145): the technician issues the code with IssueCode and the
		// caller types it.
		if x.CodeFromTech {
			return apperr.Conflict("tech_code", "This session issues its code from the console.")
		}
		// While the link mode is own_test only the person who made the
		// link accepts a session from it.
		if x.Test {
			var maker *uuid.UUID
			if err := tx.QueryRow(ctx, `SELECT created_by FROM quick_assist_links WHERE id = $1`, x.LinkID).Scan(&maker); err != nil {
				return err
			}
			if c.Principal == nil || maker == nil || *maker != c.Principal.UserID {
				forbidden = true
				return s.audit.Write(ctx, tx, s.sessionEvent(c.Actor, x, ActionAccept, audit.Denied, map[string]any{"reason": "test_link_other_person"}))
			}
		}
		if !codePattern.MatchString(code) || !compare(codeHash(x.ID, code), hash) {
			var fails int
			if err := tx.QueryRow(ctx, `UPDATE quick_assist_sessions SET code_failures = code_failures + 1 WHERE id = $1 RETURNING code_failures`, x.ID).Scan(&fails); err != nil {
				return err
			}
			wrong = &ErrWrongCode{Left: MaxCodeFailures - fails}
			if fails >= MaxCodeFailures {
				wrong.Left = 0
				if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = 'declined', end_reason = 'code_failed', ended_at = now() WHERE id = $1`, x.ID); err != nil {
					return err
				}
				return s.audit.Write(ctx, tx, s.sessionEvent(c.Actor, x, ActionDecline, audit.Denied, map[string]any{"reason": "code_failed"}))
			}
			return nil
		}
		var by *uuid.UUID
		if c.Principal != nil {
			by = &c.Principal.UserID
		}
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = 'active', accepted_by = $2, accepted_at = now(), last_activity_at = now() WHERE id = $1`, x.ID, by); err != nil {
			return err
		}
		x.State, x.AcceptedBy = SessionActive, by
		out = x
		return s.audit.Write(ctx, tx, s.sessionEvent(c.Actor, x, ActionAccept, audit.Success, nil))
	})
	if err != nil {
		return nil, err
	}
	if forbidden {
		return nil, apperr.Forbidden()
	}
	if out != nil || (wrong != nil && wrong.Left == 0) {
		s.notify(org, id, SessionActive)
	}
	if wrong != nil {
		return nil, wrong
	}
	return out, nil
}

// IssueCode is how a technician takes a tech-issued-code session (ADR-0145):
// the console has no code to type, so the server mints the six-digit code,
// stores its hash, records this technician as the one accepting it, and
// returns the code once, to this console only, to read to the caller. The
// caller types it into the runner (SubmitCode), which makes the session
// active. Calling it again, while the session is still waiting, issues a fresh
// code (a technician who lost the first one), but only for the technician who
// took it. It is refused for an ordinary session, which the caller's code
// accepts instead.
func (s *Service) IssueCode(ctx context.Context, c access.Caller, id uuid.UUID) (*Session, string, error) {
	code := NewCode()
	var out *Session
	var org uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, _, err := s.loadSession(ctx, tx, c, id)
		if err != nil {
			return err
		}
		org = x.Organization
		if !mayAct(c, x, rbac.PermQASession) {
			return apperr.Forbidden()
		}
		if !devscope.Allowed(x.Organization) {
			return apperr.Forbidden()
		}
		if !x.CodeFromTech {
			return apperr.Conflict("not_tech_code", "This session uses the caller's code.")
		}
		if x.State != SessionRequested || s.now().Sub(x.RequestedAt) >= RequestWait {
			return apperr.Conflict("not_waiting", "This request is no longer waiting.")
		}
		var me *uuid.UUID
		if c.Principal != nil {
			me = &c.Principal.UserID
		}
		// The first technician to take it claims it; only they may reissue.
		if x.AcceptedBy != nil && (me == nil || *x.AcceptedBy != *me) {
			return apperr.Conflict("claimed", "Another technician is handling this request.")
		}
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions
			SET session_code_hash = $2, code_failures = 0, accepted_by = $3 WHERE id = $1`,
			x.ID, codeHash(x.ID, code), me); err != nil {
			return err
		}
		x.AcceptedBy = me
		out = x
		return s.audit.Write(ctx, tx, s.sessionEvent(c.Actor, x, ActionAccept, audit.Success, map[string]any{"codeFromTech": true}))
	})
	if err != nil {
		return nil, "", err
	}
	// The console push wakes the runner's held poll so it shows the input box.
	s.notify(org, id, SessionRequested)
	return out, code, nil
}

// SubmitCode is the caller typing, into the runner, the code the technician
// read to them (ADR-0145, the tech-issued-code mode). It is the runner's call,
// authenticated as the session's device. A match makes the session active;
// three wrong entries decline it with code_failed, exactly as a wrong typed
// code does in the ordinary mode.
func (s *Service) SubmitCode(ctx context.Context, device uuid.UUID, code string) error {
	var wrong *ErrWrongCode
	var org, sid uuid.UUID
	activated := false
	declined := false
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var id uuid.UUID
		var hash []byte
		err := tx.QueryRow(ctx, `SELECT id, organization_id, session_code_hash FROM quick_assist_sessions
			WHERE device_id = $1 AND state = 'requested' AND code_from_tech AND session_code_hash IS NOT NULL
			ORDER BY requested_at DESC LIMIT 1 FOR UPDATE`, device).Scan(&id, &org, &hash)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.Conflict("no_code", "Your technician has not given you a code yet.")
		}
		if err != nil {
			return err
		}
		sid = id
		if !codePattern.MatchString(code) || !compare(codeHash(id, code), hash) {
			var fails int
			if err := tx.QueryRow(ctx, `UPDATE quick_assist_sessions SET code_failures = code_failures + 1 WHERE id = $1 RETURNING code_failures`, id).Scan(&fails); err != nil {
				return err
			}
			wrong = &ErrWrongCode{Left: MaxCodeFailures - fails}
			if fails >= MaxCodeFailures {
				wrong.Left = 0
				declined = true
				if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = 'declined', end_reason = 'code_failed', ended_at = now() WHERE id = $1`, id); err != nil {
					return err
				}
			}
			return nil
		}
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = 'active', accepted_at = now(), last_activity_at = now() WHERE id = $1`, id); err != nil {
			return err
		}
		activated = true
		return nil
	})
	if err != nil {
		return err
	}
	if activated || declined {
		s.notify(org, sid, SessionActive)
	}
	if wrong != nil {
		return wrong
	}
	return nil
}

// Decline refuses a waiting request.
func (s *Service) Decline(ctx context.Context, c access.Caller, id uuid.UUID) error {
	var org uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, _, err := s.loadSession(ctx, tx, c, id)
		if err != nil {
			return err
		}
		org = x.Organization
		if !mayAct(c, x, rbac.PermQASession) {
			return apperr.Forbidden()
		}
		if x.State != SessionRequested {
			return apperr.Conflict("not_waiting", "This request is no longer waiting.")
		}
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = 'declined', end_reason = 'declined', ended_at = now() WHERE id = $1`, x.ID); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.sessionEvent(c.Actor, x, ActionDecline, audit.Success, map[string]any{"reason": "declined"}))
	})
	if err == nil {
		s.notify(org, id, SessionDeclined)
	}
	return err
}

// holder is the holder rule: the person who accepted, or someone who may
// take sessions over.
func holder(c access.Caller, x *Session) bool {
	if c.Principal != nil && x.AcceptedBy != nil && *x.AcceptedBy == c.Principal.UserID {
		return true
	}
	return mayAct(c, x, rbac.PermQATakeover)
}

// End ends an active session at once: it is in the Ended list when this
// returns, and its remote node and EasyPatch token go. The runner then cleans
// up and reports, and the session shows that as its cleanup state.
func (s *Service) End(ctx context.Context, c access.Caller, id uuid.UUID) error {
	var org uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, _, err := s.loadSession(ctx, tx, c, id)
		if err != nil {
			return err
		}
		org = x.Organization
		if !mayAct(c, x, rbac.PermQASession) {
			return apperr.Forbidden()
		}
		if x.State != SessionActive && x.State != SessionRequested {
			return apperr.Conflict("not_active", "This session has ended.")
		}
		if !holder(c, x) {
			return apperr.Forbidden()
		}
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = 'ended', end_reason = 'technician', ended_at = now() WHERE id = $1`, x.ID); err != nil {
			return err
		}
		if x.DeviceID != nil {
			s.sessionEnded(ctx, tx, x.ID, *x.DeviceID)
		}
		s.removeSessionPatch(ctx, tx, x.ID)
		return s.audit.Write(ctx, tx, s.sessionEvent(c.Actor, x, ActionEnd, audit.Success, map[string]any{"reason": "technician"}))
	})
	if err == nil {
		s.notify(org, id, SessionEnded)
	}
	return err
}

// Takeover hands an active session to the caller, who needs the takeover
// permission.
func (s *Service) Takeover(ctx context.Context, c access.Caller, id uuid.UUID) error {
	var org uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, _, err := s.loadSession(ctx, tx, c, id)
		if err != nil {
			return err
		}
		org = x.Organization
		if !mayAct(c, x, rbac.PermQATakeover) {
			return apperr.Forbidden()
		}
		if x.State != SessionActive || c.Principal == nil {
			return apperr.Conflict("not_active", "Only an active session can be taken over.")
		}
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET accepted_by = $2, last_activity_at = now() WHERE id = $1`, x.ID, c.Principal.UserID); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.sessionEvent(c.Actor, x, ActionTakeover, audit.Success, map[string]any{"from": x.AcceptedBy}))
	})
	if err == nil {
		s.notify(org, id, SessionActive)
	}
	return err
}

// Cleanup is a runner's signed report of what it removed.
type Cleanup struct {
	Result string `json:"result"` // verified or residue
	Checks []struct {
		Name   string `json:"name"`
		OK     bool   `json:"ok"`
		Detail string `json:"detail,omitempty"`
	} `json:"checks"`
	ManifestSHA256 string `json:"manifestSha256"`
}

// RunnerEnd records the runner's end of its session. It is called twice. The
// first call has no report: the runner says the session is ending before it
// cleans up, so the session is ended, its node and EasyPatch token go, and the
// console is told at once. The session's key still works, since the runner has
// a report to sign. The second call carries the cleanup report, and then the
// key is revoked. A report that never comes is closed as unconfirmed by the
// sweep.
func (s *Service) RunnerEnd(ctx context.Context, device uuid.UUID, ip netip.Addr, reason string, rep *Cleanup) error {
	reason = clean(reason, 40)
	if reason == "" {
		reason = "runner"
	}
	result := "unconfirmed"
	var raw []byte
	if rep != nil {
		if rep.Result != "verified" && rep.Result != "residue" {
			return apperr.Invalid("result", "Use verified or residue.")
		}
		result = rep.Result
		var err error
		if raw, err = json.Marshal(rep); err != nil || len(raw) > maxReport {
			return apperr.Invalid("checks", "The report is too large.")
		}
	}
	var changedOrg, changedID uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var id uuid.UUID
		var state string
		if err := tx.QueryRow(ctx, `SELECT id, state FROM quick_assist_sessions WHERE device_id = $1 FOR UPDATE`, device).Scan(&id, &state); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return apperr.NotFound()
			}
			return err
		}
		if state == SessionConverted && rep == nil {
			return nil // the report that moves the session follows
		}
		if state == SessionConverted {
			// The permanent agent answered: the session moves to its device
			// and the temporary one goes, with its key, after this report.
			var newDev uuid.UUID
			if err := tx.QueryRow(ctx, `SELECT converted_device_id FROM quick_assist_sessions WHERE id = $1`, id).Scan(&newDev); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET device_id = $2, cleanup = $3, cleanup_report = $4, ended_at = coalesce(ended_at, now()) WHERE id = $1`, id, newDev, result, raw); err != nil {
				return err
			}
			s.sessionEnded(ctx, tx, id, device)
			s.removeSessionPatch(ctx, tx, id)
			if _, err := tx.Exec(ctx, `DELETE FROM devices WHERE id = $1 AND quick_assist`, device); err != nil {
				return err
			}
			var org uuid.UUID
			if err := tx.QueryRow(ctx, `SELECT organization_id FROM quick_assist_sessions WHERE id = $1`, id).Scan(&org); err != nil {
				return err
			}
			return s.audit.Write(ctx, tx, audit.Event{
				Actor:  audit.Actor{Type: audit.ActorAgent, ID: device, Label: "quick assist runner", SourceIP: ip},
				Action: ActionCleanup, OrganizationID: org, DeviceID: newDev, TargetType: "quick_assist_session", TargetID: id.String(),
				Outcome: audit.Success, Details: map[string]any{"result": result, "reason": "converted"},
			})
		}
		live := state == SessionRequested || state == SessionActive
		if live {
			state = SessionEnded
			if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = 'ended', end_reason = $2, ended_at = now() WHERE id = $1`, id, reason); err != nil {
				return err
			}
		}
		var org uuid.UUID
		if err := tx.QueryRow(ctx, `SELECT organization_id FROM quick_assist_sessions WHERE id = $1`, id).Scan(&org); err != nil {
			return err
		}
		changedOrg, changedID = org, id
		s.sessionEnded(ctx, tx, id, device)
		s.removeSessionPatch(ctx, tx, id)
		if rep == nil {
			// Ending, report to follow: the cleanup stays "none" (shown as
			// running) and the key stays until the report or the sweep.
			if !live {
				return nil // the technician or the sweep ended it already, and audited that
			}
			return s.audit.Write(ctx, tx, audit.Event{
				Actor:  audit.Actor{Type: audit.ActorAgent, ID: device, Label: "quick assist runner", SourceIP: ip},
				Action: ActionEnd, OrganizationID: org, DeviceID: device, TargetType: "quick_assist_session", TargetID: id.String(),
				Outcome: audit.Success, Details: map[string]any{"reason": reason},
			})
		}
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET cleanup = $2, cleanup_report = $3 WHERE id = $1`, id, result, raw); err != nil {
			return err
		}
		// The key stops working: nothing signed by it is accepted again.
		if _, err := tx.Exec(ctx, `UPDATE devices SET agent_public_key = NULL, enrolled_at = NULL WHERE id = $1`, device); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor:  audit.Actor{Type: audit.ActorAgent, ID: device, Label: "quick assist runner", SourceIP: ip},
			Action: ActionCleanup, OrganizationID: org, DeviceID: device, TargetType: "quick_assist_session", TargetID: id.String(),
			Outcome: audit.Success, Details: map[string]any{"result": result, "reason": reason},
		})
	})
	if err == nil && changedID != uuid.Nil {
		s.notify(changedOrg, changedID, SessionEnded)
	}
	return err
}

// NodeRemover removes a MeshCentral node by its id (the mesh client's
// RemoveDevice); the app sets it when remote access is on.
type NodeRemover func(ctx context.Context, nodeID string) error

// SetNodeRemover sets what removes a session's node when the session ends.
func (s *Service) SetNodeRemover(f NodeRemover) { s.removeNode = f }

// SetMeshNode records the MeshAgent node the runner started for its session,
// so the console's remote tools reach the computer. The key is what the
// runner's MeshAgent printed for its own database.
func (s *Service) SetMeshNode(ctx context.Context, device uuid.UUID, nodeID string, steps MeshSteps) error {
	key, err := agentproto.MeshNodeKey(nodeID)
	if err != nil {
		return apperr.Invalid("nodeId", "That is not a MeshAgent node id.")
	}
	if err := s.checkNodeTag(ctx, device, key); err != nil {
		return err
	}
	var org, sid uuid.UUID
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE devices SET mesh_node_id = $2 WHERE id = $1 AND quick_assist
			AND EXISTS (SELECT 1 FROM quick_assist_sessions s WHERE s.device_id = $1 AND s.state IN ('requested', 'active'))`, device, key)
		if database.IsUniqueViolation(err) {
			return apperr.Conflict("node_in_use", "That node belongs to another device.")
		}
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return apperr.NotFound()
		}
		return s.recordMeshSteps(ctx, tx, device, steps, &org, &sid)
	})
	if err == nil {
		s.notify(org, sid, SessionActive)
		// MeshAgent may have connected before the server knew its id; then no
		// event of MeshCentral's is coming, so the devices are read again now.
		if s.syncNodes != nil {
			s.syncNodes()
		}
	}
	return err
}

// SetNodeSync sets what asks the remote service to read MeshCentral's devices
// again soon.
func (s *Service) SetNodeSync(f func()) { s.syncNodes = f }

// OnSiteMade sets what is told that an organization's Quick Assist site was
// made, so that its MeshCentral group is made at once. It must not block.
func (s *Service) OnSiteMade(f func()) { s.siteMade = f }

// ConsoleReady records when the technician who holds the session first had
// Connect on the screen, the last step of a start. It is a measurement only:
// it changes no right, and it is taken only once, after the computer is
// online for remote control.
func (s *Service) ConsoleReady(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, _, err := s.loadSession(ctx, tx, c, id)
		if err != nil {
			return err
		}
		if !mayAct(c, x, rbac.PermQASession) {
			return apperr.Forbidden()
		}
		if !holder(c, x) {
			return apperr.Forbidden()
		}
		_, err = tx.Exec(ctx, `UPDATE quick_assist_sessions SET step_times = jsonb_build_object('consoleReady', to_jsonb($2::timestamptz)) || step_times
			WHERE id = $1 AND state = 'active' AND jsonb_exists(step_times, 'nodeOnline')`, id, s.now())
		return err
	})
}

// NodeTags looks up the Tag MeshCentral holds for a node (the mesh client's
// Nodes); found is false for a node it does not know yet. The app sets it
// when remote access is on.
type NodeTags func(ctx context.Context, nodeKey string) (tag string, found bool, err error)

// SetNodeTags sets what the node cross-check reads.
func (s *Service) SetNodeTags(f NodeTags) { s.nodeTags = f }

// SessionTag is the Tag the runner puts in its MeshAgent's settings: the
// session's id without dashes (ADR-0080).
func SessionTag(session uuid.UUID) string { return strings.ReplaceAll(session.String(), "-", "") }

// TagMatches says whether a node's Tag belongs to the session.
func TagMatches(tag string, session uuid.UUID) bool {
	return strings.EqualFold(strings.TrimSpace(tag), SessionTag(session))
}

// checkNodeTag refuses a node that MeshCentral already knows with a Tag other
// than the session's, so a runner cannot name another computer's node. A node
// MeshCentral does not know yet passes here; the remote service checks it
// when it appears.
func (s *Service) checkNodeTag(ctx context.Context, device uuid.UUID, key string) error {
	if s.nodeTags == nil {
		return nil
	}
	tag, found, err := s.nodeTags(ctx, key)
	if err != nil || !found {
		return nil //nolint:nilerr // MeshCentral cannot say; the remote service checks later
	}
	var sid, org uuid.UUID
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id FROM quick_assist_sessions WHERE device_id = $1 AND state IN ('requested','active')`, device).Scan(&sid, &org)
	})
	if err != nil {
		return apperr.NotFound()
	}
	if TagMatches(tag, sid) {
		return nil
	}
	_ = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return s.audit.Write(ctx, tx, audit.Event{
			Actor:  audit.Actor{Type: audit.ActorAgent, ID: device, Label: "quick assist runner"},
			Action: ActionNodeRefused, OrganizationID: org, DeviceID: device, TargetType: "quick_assist_session", TargetID: sid.String(),
			Outcome: audit.Denied, Details: map[string]any{"reason": "tag_mismatch"},
		})
	})
	return apperr.Conflict("node_mismatch", "That node does not belong to this session.")
}

// NotifyMesh tells the console's streams that a session's MeshAgent
// connected or disconnected. The remote service calls it.
func (s *Service) NotifyMesh(org, session uuid.UUID) { s.notify(org, session, SessionMesh) }

// MeshSteps are the runner's own times, all from the runner's own clock, so
// the server's and the computer's clocks never meet. The Ago fields are
// milliseconds before the report that carries them (the download and the
// user's Allow come before the accept); the others are milliseconds after the
// runner heard of the accept.
type MeshSteps struct {
	AllowAgoMs           int64 `json:"allowAgoMs"`
	DownloadStartedAgoMs int64 `json:"downloadStartedAgoMs"`
	DownloadDoneAgoMs    int64 `json:"downloadDoneAgoMs"`
	MeshStartedMs        int64 `json:"meshStartedMs"`
	NodeIDFoundMs        int64 `json:"nodeIdFoundMs"`
}

// recordMeshSteps stores the steps of a session's start that the runner
// reports with its node id, and the time the server saw the id.
func (s *Service) recordMeshSteps(ctx context.Context, tx pgx.Tx, device uuid.UUID, in MeshSteps, org, sid *uuid.UUID) error {
	var raw []byte
	if err := tx.QueryRow(ctx, `SELECT id, organization_id, step_times FROM quick_assist_sessions WHERE device_id = $1 AND state IN ('requested','active')`, device).Scan(sid, org, &raw); err != nil {
		return err
	}
	var steps map[string]time.Time
	if json.Unmarshal(raw, &steps) != nil || steps == nil {
		steps = map[string]time.Time{}
	}
	now := s.now()
	add := map[string]time.Time{StepNodeIDSeen: now}
	// A time that is not plausible is dropped.
	plausible := func(ms int64) bool { return ms > 0 && ms < int64(time.Hour/time.Millisecond) }
	for k, ms := range map[string]int64{StepAllowed: in.AllowAgoMs, StepDownloadStarted: in.DownloadStartedAgoMs, StepDownloadDone: in.DownloadDoneAgoMs} {
		if plausible(ms) {
			add[k] = now.Add(-time.Duration(ms) * time.Millisecond)
		}
	}
	if told, ok := steps[StepRunnerTold]; ok {
		for k, ms := range map[string]int64{StepMeshStarted: in.MeshStartedMs, StepNodeIDFound: in.NodeIDFoundMs} {
			if plausible(ms) {
				add[k] = told.Add(time.Duration(ms) * time.Millisecond)
			}
		}
	}
	out, err := json.Marshal(add)
	if err != nil {
		return err
	}
	// Merged in the database: the remote service adds its own step too.
	_, err = tx.Exec(ctx, `UPDATE quick_assist_sessions SET step_times = step_times || $2::jsonb WHERE device_id = $1 AND state IN ('requested','active')`, device, out)
	return err
}

// EngineSteps are the Direct engine's own times, in milliseconds after the
// runner heard of the accept (the runner's clock against the runner's clock).
type EngineSteps struct {
	DirectStartedMs    int64 `json:"directStartedMs"`
	DirectFirstFrameMs int64 `json:"directFirstFrameMs"`
}

// SetEngineSteps records the Direct engine's step times for the runner's
// session. It is the measurement of ADR-0095: accepted to first frame.
func (s *Service) SetEngineSteps(ctx context.Context, device uuid.UUID, in EngineSteps) error {
	var org, sid uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var raw []byte
		err := tx.QueryRow(ctx, `SELECT id, organization_id, step_times FROM quick_assist_sessions WHERE device_id = $1 AND state = 'active' FOR UPDATE`, device).Scan(&sid, &org, &raw)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		var steps map[string]time.Time
		if json.Unmarshal(raw, &steps) != nil {
			steps = nil
		}
		told, ok := steps[StepRunnerTold]
		if !ok {
			return nil
		}
		add := map[string]time.Time{}
		for k, ms := range map[string]int64{StepDirectStarted: in.DirectStartedMs, StepDirectFirstFrame: in.DirectFirstFrameMs} {
			if ms > 0 && ms < int64(time.Hour/time.Millisecond) {
				add[k] = told.Add(time.Duration(ms) * time.Millisecond)
			}
		}
		out, err := json.Marshal(add)
		if err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `UPDATE quick_assist_sessions SET step_times = step_times || $2::jsonb WHERE id = $1`, sid, out)
		return err
	})
	if err == nil {
		s.notify(org, sid, SessionActive)
	}
	return err
}

// FallbackToMesh records that the runner could not start the engine that was
// chosen and uses MeshAgent instead. The reason is said on the session row.
func (s *Service) FallbackToMesh(ctx context.Context, device uuid.UUID, reason string) error {
	var org, sid uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `UPDATE quick_assist_sessions SET engine = 'meshagent', engine_note = $2
			WHERE device_id = $1 AND state IN ('requested', 'active') AND engine <> 'meshagent' RETURNING id, organization_id`,
			device, clean(reason, 300)).Scan(&sid, &org)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor:  audit.Actor{Type: audit.ActorAgent, ID: device, Label: "quick assist runner"},
			Action: ActionEngineFallback, OrganizationID: org, DeviceID: device, TargetType: "quick_assist_session", TargetID: sid.String(),
			Outcome: audit.Success, Details: map[string]any{"from": EngineDirect, "reason": clean(reason, 300)},
		})
	})
	if err == nil {
		// The stream of an engine that is no longer the session's ends now, so
		// the console drops its viewer and follows the session to MeshAgent.
		s.relay.closeSession(sid, "The session continues with MeshAgent.")
		s.notify(org, sid, SessionActive)
	}
	return err
}

// removeSessionNode deletes the node a session made, best effort: a node
// left by a crash is removed when the session sweep marks the session lost.
func (s *Service) removeSessionNode(ctx context.Context, tx pgx.Tx, device uuid.UUID) {
	if s.removeNode == nil {
		return
	}
	var node *string
	if err := tx.QueryRow(ctx, `SELECT mesh_node_id FROM devices WHERE id = $1 AND quick_assist`, device).Scan(&node); err != nil || node == nil {
		return
	}
	n := *node
	go func() {
		c, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
		defer cancel()
		_ = s.removeNode(c, n)
	}()
}

// Sweep does the server's periodic work: it declines requests nobody
// accepted, marks sessions whose runner went quiet as lost, ends those past
// their length, closes cleanups never reported as unconfirmed, and deletes
// what is past retention. Each organization is checked with devscope first.
func (s *Service) Sweep(ctx context.Context) error {
	now := s.now()
	lim, err := s.LoadSettings(ctx)
	if err != nil {
		return err
	}
	swept := false
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		type row struct {
			id, org uuid.UUID
			device  *uuid.UUID
		}
		do := func(query string, args []any, state, reason string, action string) error {
			rows, err := tx.Query(ctx, query, args...)
			if err != nil {
				return err
			}
			var hit []row
			for rows.Next() {
				var r row
				if err := rows.Scan(&r.id, &r.org, &r.device); err != nil {
					rows.Close()
					return err
				}
				if devscope.Allowed(r.org) {
					hit = append(hit, r)
				}
			}
			rows.Close()
			if err := rows.Err(); err != nil {
				return err
			}
			swept = swept || len(hit) > 0
			for _, r := range hit {
				if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET state = $2, end_reason = $3, ended_at = $4,
						cleanup = CASE WHEN $2 = 'lost' THEN 'unconfirmed' ELSE cleanup END WHERE id = $1`, r.id, state, reason, now); err != nil {
					return err
				}
				e := audit.Event{Actor: audit.SystemActor("quickassist"), Action: action, OrganizationID: r.org,
					TargetType: "quick_assist_session", TargetID: r.id.String(), Outcome: audit.Success, Details: map[string]any{"reason": reason}}
				if r.device != nil {
					e.DeviceID = *r.device
				}
				if err := s.audit.Write(ctx, tx, e); err != nil {
					return err
				}
			}
			return nil
		}
		if err := do(`SELECT id, organization_id, device_id FROM quick_assist_sessions WHERE state = 'requested' AND requested_at < $1 FOR UPDATE`,
			[]any{now.Add(-RequestWait)}, SessionDeclined, "not_accepted", ActionDecline); err != nil {
			return err
		}
		if err := do(`SELECT id, organization_id, device_id FROM quick_assist_sessions WHERE state = 'active' AND expires_at < $1 FOR UPDATE`,
			[]any{now}, SessionEnded, EndMaxLength, ActionEnd); err != nil {
			return err
		}
		if err := do(`SELECT id, organization_id, device_id FROM quick_assist_sessions WHERE state = 'active' AND last_activity_at < $1 FOR UPDATE`,
			[]any{now.Add(-lim.Idle())}, SessionEnded, EndIdle, ActionEnd); err != nil {
			return err
		}
		if err := do(`SELECT id, organization_id, device_id FROM quick_assist_sessions WHERE state IN ('requested','active') AND last_seen_at < $1 FOR UPDATE`,
			[]any{now.Add(-LostAfter)}, SessionLost, "lost", ActionLost); err != nil {
			return err
		}
		// Ended sessions whose runner never reported: unconfirmed, and the
		// key stops working.
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET cleanup = 'unconfirmed'
			WHERE state IN ('ended','declined') AND cleanup = 'none' AND ended_at < $1 AND organization_id = ANY($2)`,
			now.Add(-CleanupWait), s.allowedOrgs(ctx, tx)); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE devices SET agent_public_key = NULL, enrolled_at = NULL
			WHERE quick_assist AND agent_public_key IS NOT NULL AND id IN (SELECT device_id FROM quick_assist_sessions WHERE state IN ('ended','declined','lost') AND cleanup <> 'none')`); err != nil {
			return err
		}
		// The EasyPatch token and endpoint of a session that ended without
		// its runner saying so (lost, past its length), or whose removal
		// failed, are revoked now.
		prows, err := tx.Query(ctx, `SELECT id FROM quick_assist_sessions
			WHERE state IN ('ended','declined','lost') AND easypatch_state = 'issued' AND organization_id = ANY($1)`, s.allowedOrgs(ctx, tx))
		if err != nil {
			return err
		}
		var stale []uuid.UUID
		for prows.Next() {
			var id uuid.UUID
			if err := prows.Scan(&id); err != nil {
				prows.Close()
				return err
			}
			stale = append(stale, id)
		}
		prows.Close()
		if err := prows.Err(); err != nil {
			return err
		}
		for _, id := range stale {
			s.removeSessionPatch(ctx, tx, id)
		}
		// Retention.
		old := now.Add(-time.Duration(lim.RetentionDays) * 24 * time.Hour)
		if _, err := tx.Exec(ctx, `DELETE FROM devices WHERE quick_assist AND id IN (SELECT device_id FROM quick_assist_sessions WHERE ended_at < $1 AND state <> 'converted' AND organization_id = ANY($2))`,
			old, s.allowedOrgs(ctx, tx)); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `DELETE FROM quick_assist_sessions WHERE ended_at < $1 AND organization_id = ANY($2)`, old, s.allowedOrgs(ctx, tx))
		return err
	})
	if err == nil && swept {
		s.notify(uuid.Nil, uuid.Nil, "")
	}
	return err
}

// allowedOrgs lists the organizations the dev scope lets automatic work
// reach.
func (s *Service) allowedOrgs(ctx context.Context, tx pgx.Tx) []uuid.UUID {
	rows, err := tx.Query(ctx, `SELECT id FROM organizations`)
	if err != nil {
		return nil
	}
	defer rows.Close()
	out := []uuid.UUID{}
	for rows.Next() {
		var id uuid.UUID
		if rows.Scan(&id) == nil && devscope.Allowed(id) {
			out = append(out, id)
		}
	}
	return out
}

// Run sweeps once a minute, and the permanent links once an hour, until the context ends.
func (s *Service) Run(ctx context.Context) {
	t := time.NewTicker(time.Minute)
	defer t.Stop()
	var linksAt time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			_ = s.Sweep(ctx)
			// Stale links are checked once an hour.
			if now := s.now(); now.Sub(linksAt) >= time.Hour {
				linksAt = now
				_ = s.SweepLinks(ctx)
			}
		}
	}
}

// NewCode returns a six-digit session code (for runners and tests).
func NewCode() string {
	b := make([]byte, 4)
	for {
		_, _ = rand.Read(b)
		n := uint32(b[0])<<24 | uint32(b[1])<<16 | uint32(b[2])<<8 | uint32(b[3])
		if n < 4_000_000_000 { // avoid modulo bias
			return pad6(n % 1_000_000)
		}
	}
}

func pad6(n uint32) string {
	s := itoa(int(n))
	return strings.Repeat("0", 6-len(s)) + s
}

// TouchSession records activity on the device's active session, which keeps
// it from the idle limit. A device with no active session is left alone.
func (s *Service) TouchSession(ctx context.Context, device uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error { return TouchTx(ctx, tx, device) })
}

// TouchTx is TouchSession in the caller's transaction.
func TouchTx(ctx context.Context, tx pgx.Tx, devices ...uuid.UUID) error {
	_, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET last_activity_at = now() WHERE device_id = ANY($1) AND state = 'active'`, devices)
	return err
}

// ExtendSession lengthens an active session by the configured session length,
// once. Only the holder, or someone who may take sessions over, can.
func (s *Service) ExtendSession(ctx context.Context, c access.Caller, id uuid.UUID) (*Session, error) {
	var out *Session
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, _, err := s.loadSession(ctx, tx, c, id)
		if err != nil {
			return err
		}
		if !mayAct(c, x, rbac.PermQASession) {
			return apperr.Forbidden()
		}
		if !devscope.Allowed(x.Organization) {
			return apperr.Forbidden()
		}
		if x.State != SessionActive || !s.now().Before(x.ExpiresAt) {
			return apperr.Conflict("not_active", "Only a running session can be extended.")
		}
		if !holder(c, x) {
			return apperr.Forbidden()
		}
		if x.Extended {
			return apperr.Conflict("already_extended", "A session can be extended once.")
		}
		lim, err := loadSettingsTx(ctx, tx)
		if err != nil {
			return err
		}
		x.ExpiresAt = x.ExpiresAt.Add(lim.MaxSessionLength())
		x.Extended = true
		if _, err := tx.Exec(ctx, `UPDATE quick_assist_sessions SET expires_at = $2, extended = true, last_activity_at = now() WHERE id = $1`, x.ID, x.ExpiresAt); err != nil {
			return err
		}
		out = x
		return s.audit.Write(ctx, tx, s.sessionEvent(c.Actor, x, ActionExtend, audit.Success, map[string]any{"expiresAt": x.ExpiresAt}))
	})
	return out, err
}
