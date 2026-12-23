// Package helpdesk is Get help (ADR-0121): a support request from the person
// at a computer, with optional screenshots, which operators take, answer and
// close, and from which they can ask to see the person's screen.
//
// The request arrives through the EasyRMM agent, signed with the device key.
// Its words and pictures are the person's own: they are never written to the
// audit log or a log line, and a notification carries neither.
package helpdesk

import (
	"context"
	"errors"
	"log/slog"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The audit actions of this package.
const (
	ActionSettings         = "help.settings.update"
	ActionCreate           = "help.request.create"
	ActionTake             = "help.request.take"
	ActionClose            = "help.request.close"
	ActionReopen           = "help.request.reopen"
	ActionNote             = "help.request.note"
	ActionScreenshotView   = "help.screenshot.view"
	ActionScreenshotDelete = "help.screenshot.delete"
	ActionScreenshotExpire = "help.screenshot.expire"
	ActionConnectAsk       = "help.connect.ask"
	ActionConnectAllow     = "help.connect.allow"
	ActionConnectRefuse    = "help.connect.refuse"
	ActionConnectTimeout   = "help.connect.timeout"
	ActionConnectUnasked   = "help.connect.unasked"
)

// NoticeKind is the kind of the notice a request opens, so that a
// notification rule about notices can send it (ADR-0053).
const NoticeKind = "help_request"

// The limits of the settings and of what people may send.
const (
	DefaultLabel          = "Get help"
	MaxLabel              = 30
	DefaultScreenshotDays = 30
	MaxScreenshotDays     = 365

	// Requests a person may send from one computer, and a computer and an
	// organization may hold.
	PerUserShort        = 3
	ShortWindow         = 10 * time.Minute
	PerUserDay          = 10
	PerDeviceDay        = 20
	PerDeviceOpen       = 5
	PerOrganizationOpen = 500

	// ConnectWithin is how long the person has to answer.
	ConnectWithin = 2 * time.Minute
	// ClosedKept is how long a closed request is kept.
	ClosedKept = 365 * 24 * time.Hour
)

// Brand is the server's Quick Assist branding, shown in the tray's window.
type Brand struct {
	Title     string
	Logo      string // base64 PNG
	UpdatedAt time.Time
}

// Service keeps Get help.
type Service struct {
	db    *database.DB
	audit *audit.Logger
	log   *slog.Logger
	now   func() time.Time
	wake  func(device uuid.UUID, reason string)
	brand func(context.Context) (Brand, error)
}

// New returns a Service.
func New(db *database.DB, auditLog *audit.Logger, log *slog.Logger) *Service {
	return &Service{db: db, audit: auditLog, log: log, now: time.Now}
}

// OnWake has f ask a device's agent to check in at once, when what its tray
// shows changed. The next heartbeat carries it anyway.
func (s *Service) OnWake(f func(device uuid.UUID, reason string)) { s.wake = f }

// SetBrand gives the service the server's branding.
func (s *Service) SetBrand(f func(context.Context) (Brand, error)) { s.brand = f }

func (s *Service) poke(device uuid.UUID) {
	if s.wake != nil {
		s.wake(device, "help")
	}
}

// clean trims text a person typed and takes out what cannot be shown:
// control and format characters. Line breaks stay when multiline.
func clean(text string, multiline bool) string {
	text = strings.ReplaceAll(strings.ToValidUTF8(text, ""), "\r\n", "\n")
	text = strings.Map(func(r rune) rune {
		switch {
		case r == '\n' && multiline:
			return r
		case r == '\n' || r == '\t':
			return ' '
		case unicode.IsControl(r), unicode.Is(unicode.Cf, r), r == '\u2028', r == '\u2029':
			return -1
		}
		return r
	}, text)
	return strings.TrimSpace(text)
}

// Reference is the short name people read out for a request.
func Reference(number int64) string { return "H-" + strconv.FormatInt(number, 10) }

func userID(c access.Caller) *uuid.UUID {
	if c.Principal == nil || c.Principal.UserID == uuid.Nil {
		return nil
	}
	id := c.Principal.UserID
	return &id
}

func noRows(err error) bool { return errors.Is(err, pgx.ErrNoRows) }
