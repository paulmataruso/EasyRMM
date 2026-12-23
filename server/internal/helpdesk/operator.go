package helpdesk

import (
	"context"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Request is a help request as the console shows it.
type Request struct {
	ID               uuid.UUID  `json:"id"`
	Reference        string     `json:"reference"`
	OrganizationID   uuid.UUID  `json:"organizationId"`
	OrganizationName string     `json:"organizationName"`
	SiteID           uuid.UUID  `json:"siteId"`
	SiteName         string     `json:"siteName"`
	DeviceID         uuid.UUID  `json:"deviceId"`
	DeviceName       string     `json:"deviceName"`
	User             string     `json:"user"`
	Text             string     `json:"text"`
	State            string     `json:"state"`
	AssigneeID       *uuid.UUID `json:"assigneeId,omitempty"`
	AssigneeName     string     `json:"assigneeName,omitempty"`
	ClosingMessage   string     `json:"closingMessage,omitempty"`
	CreatedAt        time.Time  `json:"createdAt"`
	ClosedAt         *time.Time `json:"closedAt,omitempty"`
	Screenshots      int        `json:"screenshots"`
	// CanManage: the caller may take, close, reopen and write notes.
	// CanSeeScreen: the caller may see screenshots and connect.
	CanManage    bool `json:"canManage"`
	CanSeeScreen bool `json:"canSeeScreen"`
}

// Event is something that happened to a request, or an operator's note.
type Event struct {
	At    time.Time `json:"at"`
	Actor string    `json:"actor"`
	Kind  string    `json:"kind"`
	Note  string    `json:"note,omitempty"`
}

// Shot names one screenshot, without its picture.
type Shot struct {
	ID     uuid.UUID `json:"id"`
	Width  int       `json:"width"`
	Height int       `json:"height"`
}

// Connect is the latest question to the person.
type Connect struct {
	ID         uuid.UUID `json:"id"`
	Technician string    `json:"technician"`
	// Status is waiting, allow, refuse, unavailable or timeout.
	Status    string    `json:"status"`
	ExpiresAt time.Time `json:"expiresAt"`
}

// Detail is a request with its history.
type Detail struct {
	Request
	Events  []Event  `json:"events"`
	Shots   []Shot   `json:"shots"`
	Connect *Connect `json:"connect,omitempty"`
}

// Query narrows the list.
type Query struct {
	// State is active (open and in progress, the default), open,
	// in_progress, closed or all.
	State          string
	OrganizationID uuid.UUID
	SiteID         uuid.UUID
	DeviceID       uuid.UUID
	Mine           bool
	Search         string
}

// MaxListed bounds one list.
const MaxListed = 500

const columns = `r.id, r.number, r.organization_id, coalesce(o.name, ''), r.site_id, r.site_name, r.device_id, r.device_name, r.win_user, r.body,
	r.state, r.assignee_id, r.assignee_name, r.closing_message, r.created_at, r.closed_at,
	(SELECT count(*) FROM help_screenshots p WHERE p.request_id = r.id)`

const from = ` FROM help_requests r LEFT JOIN organizations o ON o.id = r.organization_id `

func scanRequest(row pgx.Row) (*Request, error) {
	r := &Request{}
	var n int64
	if err := row.Scan(&r.ID, &n, &r.OrganizationID, &r.OrganizationName, &r.SiteID, &r.SiteName, &r.DeviceID, &r.DeviceName, &r.User, &r.Text,
		&r.State, &r.AssigneeID, &r.AssigneeName, &r.ClosingMessage, &r.CreatedAt, &r.ClosedAt, &r.Screenshots); err != nil {
		return nil, err
	}
	r.Reference = Reference(n)
	return r, nil
}

func (r *Request) at() rbac.Resource { return rbac.Site(r.OrganizationID, r.SiteID) }

func (r *Request) decorate(c access.Caller) {
	r.CanManage = c.Can(rbac.PermAlertManage, r.at())
	r.CanSeeScreen = c.Can(rbac.PermRemoteDesktop, r.at())
}

// List returns the requests the caller may see: open ones first, the oldest
// first; closed ones newest first.
func (s *Service) List(ctx context.Context, c access.Caller, q Query) ([]*Request, error) {
	switch q.State {
	case "":
		q.State = "active"
	case "active", "all", "open", "in_progress", "closed":
	default:
		return nil, apperr.Invalid("state", "Use active, open, in_progress, closed or all.")
	}
	if len(q.Search) > 200 {
		return nil, apperr.Invalid("search", "Search for at most 200 characters.")
	}
	var mine *uuid.UUID
	if q.Mine {
		mine = userID(c)
	}
	out := []*Request{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+columns+from+`
			WHERE ($1 = 'all' OR ($1 = 'active' AND r.state <> 'closed') OR r.state = $1)
			  AND ($2::uuid IS NULL OR r.organization_id = $2)
			  AND ($3::uuid IS NULL OR r.site_id = $3)
			  AND ($4::uuid IS NULL OR r.device_id = $4)
			  AND ($5::uuid IS NULL OR r.assignee_id = $5)
			  AND ($6 = '' OR position(lower($6) IN lower(r.body || ' ' || r.device_name || ' ' || r.win_user)) > 0)
			ORDER BY (r.state = 'closed'), CASE WHEN r.state <> 'closed' THEN r.created_at END, r.created_at DESC
			LIMIT $7`, q.State, orNil(q.OrganizationID), orNil(q.SiteID), orNil(q.DeviceID), mine, strings.TrimSpace(q.Search), MaxListed)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			r, err := scanRequest(rows)
			if err != nil {
				return err
			}
			if !c.Can(rbac.PermAlertView, r.at()) {
				continue
			}
			r.decorate(c)
			out = append(out, r)
		}
		return rows.Err()
	})
	return out, err
}

func orNil(id uuid.UUID) *uuid.UUID {
	if id == uuid.Nil {
		return nil
	}
	return &id
}

// OpenCount is how many open requests the caller can see, for the badge.
func (s *Service) OpenCount(ctx context.Context, c access.Caller) (int, error) {
	list, err := s.List(ctx, c, Query{State: "open"})
	return len(list), err
}

// load reads a request the caller may see; one they may not is not found.
func load(ctx context.Context, tx pgx.Tx, c access.Caller, id uuid.UUID, lock bool) (*Request, error) {
	q := `SELECT ` + columns + from + ` WHERE r.id = $1`
	if lock {
		q += ` FOR UPDATE OF r`
	}
	r, err := scanRequest(tx.QueryRow(ctx, q, id))
	if noRows(err) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermAlertView, r.at()) {
		return nil, apperr.NotFound()
	}
	r.decorate(c)
	return r, nil
}

// Get returns one request with its history.
func (s *Service) Get(ctx context.Context, c access.Caller, id uuid.UUID) (*Detail, error) {
	var out *Detail
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		r, err := load(ctx, tx, c, id, false)
		if err != nil {
			return err
		}
		out = &Detail{Request: *r, Events: []Event{}, Shots: []Shot{}}
		rows, err := tx.Query(ctx, `SELECT at, actor_name, kind, note FROM help_events WHERE request_id = $1 ORDER BY id`, id)
		if err != nil {
			return err
		}
		if out.Events, err = pgx.CollectRows(rows, pgx.RowToStructByPos[Event]); err != nil {
			return err
		}
		if r.CanSeeScreen {
			rows, err = tx.Query(ctx, `SELECT id, width, height FROM help_screenshots WHERE request_id = $1 ORDER BY ordinal`, id)
			if err != nil {
				return err
			}
			if out.Shots, err = pgx.CollectRows(rows, pgx.RowToStructByPos[Shot]); err != nil {
				return err
			}
		}
		out.Connect, err = s.lastConnect(ctx, tx, id)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func (s *Service) lastConnect(ctx context.Context, tx pgx.Tx, request uuid.UUID) (*Connect, error) {
	var k Connect
	var answer *string
	err := tx.QueryRow(ctx, `SELECT id, technician, answer, expires_at FROM help_connects WHERE request_id = $1 ORDER BY asked_at DESC, id LIMIT 1`, request).
		Scan(&k.ID, &k.Technician, &answer, &k.ExpiresAt)
	if noRows(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	switch {
	case answer != nil:
		k.Status = *answer
	case s.now().After(k.ExpiresAt):
		k.Status = "timeout"
	default:
		k.Status = "waiting"
	}
	return &k, nil
}

// change runs one action of an operator on a request, under its row lock,
// with its event and audit record.
func (s *Service) change(ctx context.Context, c access.Caller, id uuid.UUID, perm rbac.Permission, action, event, note string,
	do func(ctx context.Context, tx pgx.Tx, r *Request) error,
) (*Detail, error) {
	var deviceID uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := load(ctx, tx, c, id, true)
		if err != nil {
			return err
		}
		if !c.Can(perm, r.at()) {
			return apperr.Forbidden()
		}
		deviceID = r.DeviceID
		if err := do(ctx, tx, r); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE help_requests SET updated_at = clock_timestamp() WHERE id = $1`, id); err != nil {
			return err
		}
		if event != "" {
			if err := addEvent(ctx, tx, id, r.OrganizationID, r.SiteID, userID(c), technicianName(ctx, tx, c), event, note); err != nil {
				return err
			}
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: r.OrganizationID,
			SiteID: r.SiteID, DeviceID: r.DeviceID, TargetType: "help_request", TargetID: id.String(), Details: map[string]any{"reference": r.Reference}})
	})
	if err != nil {
		return nil, err
	}
	s.poke(deviceID)
	return s.Get(ctx, c, id)
}

var errClosed = apperr.Conflict("help_closed", "The request is closed. Reopen it first.")

// Take puts the request in progress, assigned to the caller.
func (s *Service) Take(ctx context.Context, c access.Caller, id uuid.UUID) (*Detail, error) {
	return s.change(ctx, c, id, rbac.PermAlertManage, ActionTake, "taken", "", func(ctx context.Context, tx pgx.Tx, r *Request) error {
		if r.State == "closed" {
			return errClosed
		}
		if _, err := tx.Exec(ctx, `UPDATE help_requests SET state = 'in_progress', assignee_id = $2, assignee_name = $3 WHERE id = $1`,
			id, userID(c), technicianName(ctx, tx, c)); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `UPDATE notices SET acknowledged_at = now(), acknowledged_by = $2
			WHERE kind = $3 AND subject = $1 AND resolved_at IS NULL AND acknowledged_at IS NULL`, id.String(), userID(c), NoticeKind)
		return err
	})
}

// Close closes the request; message, when given, is shown to the person.
func (s *Service) Close(ctx context.Context, c access.Caller, id uuid.UUID, message string) (*Detail, error) {
	message = clean(message, true)
	if len([]rune(message)) > 2000 {
		return nil, apperr.Invalid("message", "Use at most 2,000 characters.")
	}
	return s.change(ctx, c, id, rbac.PermAlertManage, ActionClose, "closed", message, func(ctx context.Context, tx pgx.Tx, r *Request) error {
		if r.State == "closed" {
			return errClosed
		}
		if _, err := tx.Exec(ctx, `UPDATE help_requests SET state = 'closed', closed_at = now(), closing_message = $2 WHERE id = $1`, id, message); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE help_connects SET answer = 'timeout', answered_at = now() WHERE request_id = $1 AND answer IS NULL`, id); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `UPDATE notices SET resolved_at = now() WHERE kind = $2 AND subject = $1 AND resolved_at IS NULL`, id.String(), NoticeKind)
		return err
	})
}

// Reopen opens a closed request again.
func (s *Service) Reopen(ctx context.Context, c access.Caller, id uuid.UUID) (*Detail, error) {
	return s.change(ctx, c, id, rbac.PermAlertManage, ActionReopen, "reopened", "", func(ctx context.Context, tx pgx.Tx, r *Request) error {
		if r.State != "closed" {
			return apperr.Conflict("help_not_closed", "The request is not closed.")
		}
		if _, err := tx.Exec(ctx, `UPDATE help_requests SET state = 'open', closed_at = NULL, closing_message = '', assignee_id = NULL,
			assignee_name = '' WHERE id = $1`, id); err != nil {
			return err
		}
		var siteName string
		if err := tx.QueryRow(ctx, `SELECT site_name FROM help_requests WHERE id = $1`, id).Scan(&siteName); err != nil {
			return err
		}
		return openNotice(ctx, tx, r.OrganizationID, r.SiteID, r.DeviceID, id, r.Reference, r.DeviceName, siteName, r.User)
	})
}

// Note adds an internal note. The person never sees it.
func (s *Service) Note(ctx context.Context, c access.Caller, id uuid.UUID, note string) (*Detail, error) {
	note = clean(note, true)
	if n := len([]rune(note)); n < 1 || n > 2000 {
		return nil, apperr.Invalid("note", "Write a note of at most 2,000 characters.")
	}
	return s.change(ctx, c, id, rbac.PermAlertManage, ActionNote, "note", note,
		func(context.Context, pgx.Tx, *Request) error { return nil })
}

// Screenshot returns one picture. Each look is recorded.
func (s *Service) Screenshot(ctx context.Context, c access.Caller, id, shot uuid.UUID) ([]byte, error) {
	var data []byte
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := load(ctx, tx, c, id, false)
		if err != nil {
			return err
		}
		if !r.CanSeeScreen {
			return apperr.Forbidden()
		}
		err = tx.QueryRow(ctx, `SELECT data FROM help_screenshots WHERE id = $1 AND request_id = $2`, shot, id).Scan(&data)
		if noRows(err) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionScreenshotView, Outcome: audit.Success, OrganizationID: r.OrganizationID,
			SiteID: r.SiteID, DeviceID: r.DeviceID, TargetType: "help_request", TargetID: id.String(), Details: map[string]any{"reference": r.Reference}})
	})
	if err != nil {
		return nil, err
	}
	return data, nil
}

// DeleteScreenshots deletes every screenshot of a request at once.
func (s *Service) DeleteScreenshots(ctx context.Context, c access.Caller, id uuid.UUID) (*Detail, error) {
	return s.change(ctx, c, id, rbac.PermRemoteDesktop, ActionScreenshotDelete, "screenshot_deleted", "",
		func(ctx context.Context, tx pgx.Tx, _ *Request) error {
			_, err := tx.Exec(ctx, `DELETE FROM help_screenshots WHERE request_id = $1`, id)
			return err
		})
}

// Ask asks the person to allow a remote desktop session. It is a courtesy on
// the request's Connect button: the device's own remote desktop asks nothing.
func (s *Service) Ask(ctx context.Context, c access.Caller, id uuid.UUID) (*Detail, error) {
	return s.change(ctx, c, id, rbac.PermRemoteDesktop, ActionConnectAsk, "connect_asked", "", func(ctx context.Context, tx pgx.Tx, r *Request) error {
		if r.State == "closed" {
			return errClosed
		}
		var online, capable, same bool
		err := tx.QueryRow(ctx, `SELECT coalesce(d.agent_online_until > $2, false), `+hasHelp+`, d.organization_id = $3
			FROM devices d WHERE d.id = $1`, r.DeviceID, s.now(), r.OrganizationID).
			Scan(&online, &capable, &same)
		switch {
		case err != nil:
			return err
		case !same:
			return apperr.Conflict("help_device_moved", "The computer has moved to another organization.")
		case !online:
			return apperr.Conflict("help_device_offline", "The computer is not online now.")
		case !capable:
			return apperr.Conflict("help_agent_old", "The computer's EasyRMM agent cannot ask the person. Update it, or open remote desktop from the device page.")
		}
		if _, err := tx.Exec(ctx, `UPDATE help_connects SET answer = 'timeout', answered_at = now() WHERE request_id = $1 AND answer IS NULL`, id); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO help_connects (request_id, organization_id, site_id, user_id, technician, asked_at, expires_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7)`, id, r.OrganizationID, r.SiteID, userID(c), technicianName(ctx, tx, c), s.now(), s.now().Add(ConnectWithin))
		return err
	})
}

// technicianName is what the person is told: the caller's display name,
// cleaned.
func technicianName(ctx context.Context, tx pgx.Tx, c access.Caller) string {
	var name string
	_ = tx.QueryRow(ctx, `SELECT display_name FROM users WHERE id = $1`, userID(c)).Scan(&name)
	name = clean(name, false)
	if name == "" {
		return "Your IT team"
	}
	return name
}

// Unasked records that a technician connects without the person's answer,
// after none came. The device page allows the same without a record of this
// kind.
func (s *Service) Unasked(ctx context.Context, c access.Caller, id uuid.UUID) (*Detail, error) {
	return s.change(ctx, c, id, rbac.PermRemoteDesktop, ActionConnectUnasked, "connect_unasked", "", func(ctx context.Context, tx pgx.Tx, r *Request) error {
		k, err := s.lastConnect(ctx, tx, id)
		if err != nil {
			return err
		}
		if k == nil || (k.Status != "timeout" && k.Status != "unavailable") {
			return apperr.Conflict("help_no_silence", "Ask the person first. Connect without asking is only for when no answer came.")
		}
		return nil
	})
}
