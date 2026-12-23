package helpdesk

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"image/jpeg"
	"net/netip"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
)

// shownFor is how long a closed request stays in the tray.
const shownFor = 24 * time.Hour

// device is what Get help needs to know of the computer that asks.
type device struct {
	id        uuid.UUID
	org, site uuid.UUID
	name      string
	hostname  string
	orgName   string
	siteName  string
	eligible  bool
	effective effective
}

// readDevice reads a computer and whether its tray offers Get help: a
// Windows computer with the agent, not a Quick Assist one, a workstation
// unless servers are included, where it is turned on.
func readDevice(ctx context.Context, tx pgx.Tx, id uuid.UUID) (device, error) {
	d := device{id: id}
	var platform, osDesc string
	var set, reported *string
	var qa bool
	err := tx.QueryRow(ctx, `SELECT d.organization_id, d.site_id, d.name, d.hostname, o.name, s.name, coalesce(d.platform, ''),
			coalesce(d.os_description, ''), d.role, d.agent_role, d.quick_assist
		FROM devices d JOIN organizations o ON o.id = d.organization_id JOIN sites s ON s.id = d.site_id WHERE d.id = $1`, id).
		Scan(&d.org, &d.site, &d.name, &d.hostname, &d.orgName, &d.siteName, &platform, &osDesc, &set, &reported, &qa)
	if noRows(err) {
		return d, apperr.NotFound()
	}
	if err != nil {
		return d, err
	}
	if d.effective, err = readEffective(ctx, tx, d.org, d.site); err != nil {
		return d, err
	}
	d.eligible = d.effective.enabled && platform == "windows" && !qa &&
		(d.effective.includeServers || devices.Kind(set, reported, osDesc, platform) != "server")
	return d, nil
}

// Policy is what a heartbeat answer says to a Windows agent. Nil means the
// server could not tell: the agent keeps what it holds.
func (s *Service) Policy(ctx context.Context, deviceID uuid.UUID) *agentproto.HelpPolicy {
	var out *agentproto.HelpPolicy
	brand := s.brandNow(ctx)
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		d, err := readDevice(ctx, tx, deviceID)
		if err != nil {
			return err
		}
		if !d.eligible {
			out = &agentproto.HelpPolicy{}
			return nil
		}
		var count int
		var latest time.Time
		if err := tx.QueryRow(ctx, `SELECT count(*), coalesce(max(updated_at), 'epoch') FROM help_requests
			WHERE device_id = $1 AND organization_id = $2 AND (state <> 'closed' OR closed_at > $3)`,
			d.id, d.org, s.now().Add(-shownFor)).Scan(&count, &latest); err != nil {
			return err
		}
		sum := sha256.Sum256([]byte(fmt.Sprintf("%s|%d|%s|%d|%d|%d", d.effective.label, d.effective.screenshotDays, d.orgName,
			brand.UpdatedAt.UnixNano(), count, latest.UnixNano())))
		out = &agentproto.HelpPolicy{Enabled: true, Revision: hex.EncodeToString(sum[:8])}
		return nil
	})
	if err != nil {
		s.log.Warn("helpdesk: reading a device's policy failed", "error", err, "device_id", deviceID)
		return nil
	}
	return out
}

func (s *Service) brandNow(ctx context.Context) Brand {
	if s.brand == nil {
		return Brand{}
	}
	b, err := s.brand(ctx)
	if err != nil {
		s.log.Warn("helpdesk: reading the branding failed", "error", err)
	}
	return b
}

// State is what the agent shows in the trays of one computer.
func (s *Service) State(ctx context.Context, deviceID uuid.UUID) (*agentproto.HelpState, error) {
	brand := s.brandNow(ctx)
	out := &agentproto.HelpState{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		d, err := readDevice(ctx, tx, deviceID)
		if err != nil || !d.eligible {
			return err
		}
		*out = agentproto.HelpState{Enabled: true, Label: d.effective.label, Organization: d.orgName, Title: brand.Title, Logo: brand.Logo,
			ScreenshotDays: d.effective.screenshotDays}
		rows, err := tx.Query(ctx, `SELECT id::text, number, win_user, state, assignee_name, closing_message, created_at FROM help_requests
			WHERE device_id = $1 AND organization_id = $2 AND (state <> 'closed' OR closed_at > $3) ORDER BY created_at DESC LIMIT 50`,
			d.id, d.org, s.now().Add(-shownFor))
		if err != nil {
			return err
		}
		for rows.Next() {
			var r agentproto.HelpRequestStatus
			var n int64
			if err := rows.Scan(&r.ID, &n, &r.User, &r.State, &r.Assignee, &r.ClosingMessage, &r.CreatedAt); err != nil {
				rows.Close()
				return err
			}
			r.Reference = Reference(n)
			out.Requests = append(out.Requests, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		rows, err = tx.Query(ctx, `SELECT c.id::text, c.request_id::text, r.win_user, r.win_session, c.technician, c.expires_at
			FROM help_connects c JOIN help_requests r ON r.id = c.request_id
			WHERE r.device_id = $1 AND r.organization_id = $2 AND r.state <> 'closed' AND c.answer IS NULL AND c.expires_at > $3`,
			d.id, d.org, s.now())
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var a agentproto.HelpConnectAsk
			if err := rows.Scan(&a.ID, &a.RequestID, &a.User, &a.Session, &a.Technician, &a.ExpiresAt); err != nil {
				return err
			}
			out.Connects = append(out.Connects, a)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// Refusals of a submit, shown to the person as they are.
var (
	errOff      = apperr.Conflict("help_off", "Get help is not turned on for this computer.")
	errTooMany  = apperr.TooMany("help_too_many", "You have sent several requests. Wait a few minutes and try again, or phone your IT team.", ShortWindow)
	errDayLimit = apperr.TooMany("help_too_many", "No more requests can be sent from here today. Phone your IT team.", time.Hour)
	errOpen     = apperr.Conflict("help_too_many_open", "This computer already has requests waiting. Your IT team will answer them.")
)

// shot is a screenshot after it was decoded and drawn again.
type shot struct {
	data          []byte
	width, height int
}

// checkShot takes a JPEG apart and draws it again, so that only pixels are
// stored: no metadata and nothing after the picture.
func checkShot(raw []byte) (shot, error) {
	bad := apperr.Invalid("screenshots", "A screenshot is not a picture that can be used.")
	if len(raw) == 0 || len(raw) > agentproto.MaxHelpShotBytes {
		return shot{}, apperr.Invalid("screenshots", "A screenshot is at most 1 MB.")
	}
	cfg, err := jpeg.DecodeConfig(bytes.NewReader(raw))
	if err != nil || cfg.Width < 1 || cfg.Height < 1 || cfg.Width > agentproto.MaxHelpShotSide || cfg.Height > agentproto.MaxHelpShotSide {
		return shot{}, bad
	}
	img, err := jpeg.Decode(bytes.NewReader(raw))
	if err != nil {
		return shot{}, bad
	}
	for _, q := range []int{85, 60, 35} {
		var b bytes.Buffer
		if err := jpeg.Encode(&b, img, &jpeg.Options{Quality: q}); err != nil {
			return shot{}, err
		}
		if b.Len() <= agentproto.MaxHelpShotBytes*3/2 {
			return shot{data: b.Bytes(), width: cfg.Width, height: cfg.Height}, nil
		}
	}
	return shot{}, bad
}

// Submit stores a request a computer's agent carried. A request sent again
// with the same ID is taken once.
func (s *Service) Submit(ctx context.Context, deviceID uuid.UUID, ip netip.Addr, in agentproto.HelpSubmit) (*agentproto.HelpSubmitAnswer, error) {
	id, err := uuid.Parse(in.ID)
	if err != nil {
		return nil, apperr.Invalid("id", "The request has no usable ID.")
	}
	text := clean(in.Text, true)
	if n := len([]rune(text)); n < 1 || n > agentproto.MaxHelpText {
		return nil, apperr.Invalid("text", "Write what you need help with, in at most 2,000 characters.")
	}
	user := clean(in.User, false)
	if n := len([]rune(user)); n < 1 || n > agentproto.MaxHelpUser {
		return nil, apperr.Invalid("user", "The request names no user.")
	}
	if len(in.Screenshots) > agentproto.MaxHelpShots {
		return nil, apperr.Invalid("screenshots", "Send at most 4 screenshots.")
	}
	shots := make([]shot, 0, len(in.Screenshots))
	for _, raw := range in.Screenshots {
		sh, err := checkShot(raw)
		if err != nil {
			return nil, err
		}
		shots = append(shots, sh)
	}
	var number int64
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		d, err := readDevice(ctx, tx, deviceID)
		if err != nil {
			return err
		}
		// One submit at a time for an organization, so that the limits hold.
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('help:' || $1::text, 0))`, d.org); err != nil {
			return err
		}
		var owner uuid.UUID
		err = tx.QueryRow(ctx, `SELECT device_id, number FROM help_requests WHERE id = $1`, id).Scan(&owner, &number)
		if err == nil {
			if owner != deviceID {
				return apperr.Conflict("help_id_taken", "That request ID is in use.")
			}
			return nil
		}
		if !noRows(err) {
			return err
		}
		if !d.eligible {
			return errOff
		}
		if err := s.withinLimits(ctx, tx, d, user); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO help_requests (id, organization_id, site_id, site_name, device_id, device_name, win_user, win_session, body)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) RETURNING number`, id, d.org, d.site, d.siteName, d.id, d.name, user, in.Session, text).Scan(&number); err != nil {
			return err
		}
		for i, sh := range shots {
			if _, err := tx.Exec(ctx, `INSERT INTO help_screenshots (request_id, organization_id, site_id, ordinal, width, height, data)
				VALUES ($1, $2, $3, $4, $5, $6, $7)`, id, d.org, d.site, i, sh.width, sh.height, sh.data); err != nil {
				return err
			}
		}
		if err := addEvent(ctx, tx, id, d.org, d.site, nil, user, "created", ""); err != nil {
			return err
		}
		if err := openNotice(ctx, tx, d.org, d.site, d.id, id, Reference(number), d.name, d.siteName, user); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: agentActor(d, ip), Action: ActionCreate, Outcome: audit.Success,
			OrganizationID: d.org, SiteID: d.site, DeviceID: d.id, TargetType: "help_request", TargetID: id.String(),
			Details: map[string]any{"reference": Reference(number), "windowsUser": user, "screenshots": len(shots)}})
	})
	if err != nil {
		return nil, err
	}
	s.poke(deviceID)
	return &agentproto.HelpSubmitAnswer{Reference: Reference(number)}, nil
}

func (s *Service) withinLimits(ctx context.Context, tx pgx.Tx, d device, user string) error {
	now := s.now()
	var short, userDay, deviceDay, deviceOpen, orgOpen int
	err := tx.QueryRow(ctx, `SELECT
			count(*) FILTER (WHERE device_id = $1 AND lower(win_user) = lower($2) AND created_at > $3),
			count(*) FILTER (WHERE device_id = $1 AND lower(win_user) = lower($2) AND created_at > $4),
			count(*) FILTER (WHERE device_id = $1 AND created_at > $4),
			count(*) FILTER (WHERE device_id = $1 AND state <> 'closed'),
			count(*) FILTER (WHERE state <> 'closed')
		FROM help_requests WHERE organization_id = $5`, d.id, user, now.Add(-ShortWindow), now.Add(-24*time.Hour), d.org).
		Scan(&short, &userDay, &deviceDay, &deviceOpen, &orgOpen)
	switch {
	case err != nil:
		return err
	case short >= PerUserShort:
		return errTooMany
	case userDay >= PerUserDay, deviceDay >= PerDeviceDay:
		return errDayLimit
	case deviceOpen >= PerDeviceOpen, orgOpen >= PerOrganizationOpen:
		return errOpen
	}
	return nil
}

func agentActor(d device, ip netip.Addr) audit.Actor {
	return audit.Actor{Type: audit.ActorAgent, ID: d.id, Label: d.hostname, SourceIP: ip}
}

// openNotice opens the request's notice, which a notification rule about
// notices sends. It names the computer and the person, never their words.
func openNotice(ctx context.Context, tx pgx.Tx, org, site, deviceID, request uuid.UUID, ref, computer, siteName, user string) error {
	if !devscope.Allowed(org) {
		return nil
	}
	_, err := tx.Exec(ctx, `INSERT INTO notices (organization_id, kind, subject, site_id, device_id, title, detail)
		VALUES ($1, $2, $3, $4, $5, left($6, 200), left($7, 1000))
		ON CONFLICT (coalesce(organization_id, '00000000-0000-0000-0000-000000000000'::uuid), kind, subject) WHERE resolved_at IS NULL DO NOTHING`,
		org, NoticeKind, request.String(), site, deviceID, "Help request "+ref+" from "+computer,
		"Signed in as "+user+" at "+siteName+". Open Help requests in the console to read it.")
	return err
}

func addEvent(ctx context.Context, tx pgx.Tx, request, org, site uuid.UUID, actor *uuid.UUID, actorName, kind, note string) error {
	_, err := tx.Exec(ctx, `INSERT INTO help_events (request_id, organization_id, site_id, actor_id, actor_name, kind, note)
		VALUES ($1, $2, $3, $4, $5, $6, $7)`, request, org, site, actor, actorName, kind, note)
	return err
}

// Answer records what the person said to a connect question.
func (s *Service) Answer(ctx context.Context, deviceID uuid.UUID, ip netip.Addr, in agentproto.HelpConnectAnswer) error {
	id, err := uuid.Parse(in.ID)
	if err != nil {
		return apperr.NotFound()
	}
	action := map[string]string{agentproto.HelpAllow: ActionConnectAllow, agentproto.HelpRefuse: ActionConnectRefuse,
		agentproto.HelpUnavailable: ActionConnectTimeout}[in.Answer]
	if action == "" {
		return apperr.Invalid("answer", "Answer allow, refuse or unavailable.")
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		d, err := readDevice(ctx, tx, deviceID)
		if err != nil {
			return err
		}
		var request uuid.UUID
		var user string
		// One answer, in time, from the computer and the user asked.
		err = tx.QueryRow(ctx, `UPDATE help_connects c SET answer = $3, answered_at = $4 FROM help_requests r
			WHERE c.id = $1 AND r.id = c.request_id AND r.device_id = $2 AND r.organization_id = $5 AND lower(r.win_user) = lower($6)
			  AND c.answer IS NULL AND c.expires_at > $4
			RETURNING r.id, r.win_user`, id, d.id, in.Answer, s.now(), d.org, clean(in.User, false)).Scan(&request, &user)
		if noRows(err) {
			return apperr.Conflict("help_ask_over", "That question is no longer open.")
		}
		if err != nil {
			return err
		}
		kind := map[string]string{agentproto.HelpAllow: "connect_allowed", agentproto.HelpRefuse: "connect_refused",
			agentproto.HelpUnavailable: "connect_unavailable"}[in.Answer]
		if err := addEvent(ctx, tx, request, d.org, d.site, nil, user, kind, ""); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: agentActor(d, ip), Action: action, Outcome: audit.Success,
			OrganizationID: d.org, SiteID: d.site, DeviceID: d.id, TargetType: "help_request", TargetID: request.String(),
			Details: map[string]any{"windowsUser": user, "answer": in.Answer}})
	})
}
