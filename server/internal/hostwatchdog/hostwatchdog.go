// Package hostwatchdog is the console's side of the host watchdog (ADR-0097).
// The watchdog runs on the host beside the updater and reports through
// watchdog.json in the updater's status directory, which Compose mounts
// read-only into the server. The server imports its events (one row each, an
// audit record done by the watchdog, a notice for the notification channels),
// shows them on the Updates page, sets the watchdog's switches by a request
// file, and calls an optional heartbeat address every minute, so that a
// service outside EasyRMM notices when EasyRMM is down.
package hostwatchdog

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/netguard"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// Files, and what the server reads of them.
const (
	statusFile    = "watchdog.json"
	maxStatusSize = 1 << 20
	// NoticeKind is the kind of the platform notice a recovery opens, which
	// notification rules on notices hear.
	NoticeKind = "host_watchdog"
)

// How often the loop looks at the status file, and calls the heartbeat; and
// how old an event is when it is imported already acknowledged (a database
// that is new, or restored, must not raise a banner for old news).
const (
	importEvery    = 30 * time.Second
	heartbeatEvery = time.Minute
	staleEvent     = 24 * time.Hour
	retention      = 90 * 24 * time.Hour
	// refile is the least time between two requests of the same settings.
	refile = 2 * time.Minute
)

// Notices is the notification sender's platform notices (notify.Service).
type Notices interface {
	RaisePlatformNotice(ctx context.Context, kind, subject, title, detail string) error
	ResolvePlatformNotice(ctx context.Context, kind, subject string) error
}

// Service is the console's side of the watchdog.
type Service struct {
	db          *database.DB
	audit       *audit.Logger
	sealer      *secrets.Sealer
	notices     Notices
	statusDir   string
	requestsDir string
	log         *slog.Logger
	now         func() time.Time
	client      *http.Client

	mu          sync.Mutex
	hb          Heartbeat
	lastRequest time.Time
}

// New builds the service. requestsDir is empty where the console cannot
// file requests.
func New(db *database.DB, a *audit.Logger, sealer *secrets.Sealer, n Notices, statusDir, requestsDir string, log *slog.Logger) *Service {
	s := &Service{db: db, audit: a, sealer: sealer, notices: n, statusDir: statusDir, requestsDir: requestsDir, log: log, now: time.Now}
	s.client = &http.Client{
		Timeout: 10 * time.Second,
		Transport: &http.Transport{
			DialContext:       (&net.Dialer{Timeout: 5 * time.Second, Control: netguard.Control}).DialContext,
			DisableKeepAlives: true,
			Proxy:             nil,
		},
		CheckRedirect: func(_ *http.Request, via []*http.Request) error {
			if len(via) >= 3 {
				return errors.New("too many redirects")
			}
			return nil
		},
	}
	return s
}

// Switches are the watchdog's three actions.
type Switches struct {
	Restart bool `json:"restart"`
	Reboot  bool `json:"reboot"`
	Check   bool `json:"check"`
}

// Event is one thing the watchdog did or found.
type Event struct {
	ID             int64      `json:"id"`
	At             time.Time  `json:"at"`
	Kind           string     `json:"kind"`
	Severity       string     `json:"severity"`
	Service        string     `json:"service,omitempty"`
	Summary        string     `json:"summary"`
	Recovery       bool       `json:"recovery"`
	AcknowledgedAt *time.Time `json:"acknowledgedAt,omitempty"`
}

// Heartbeat is how the last call of the heartbeat address went.
type Heartbeat struct {
	At    *time.Time `json:"at,omitempty"`
	OK    bool       `json:"ok"`
	Error string     `json:"error,omitempty"`
}

// Settings is what the console keeps.
type Settings struct {
	Switches
	// HeartbeatConfigured and HeartbeatHost: the address is a secret and is
	// not shown again; its host is.
	HeartbeatConfigured bool       `json:"heartbeatConfigured"`
	HeartbeatHost       string     `json:"heartbeatHost,omitempty"`
	UpdatedAt           *time.Time `json:"updatedAt,omitempty"`
	UpdatedBy           string     `json:"updatedBy,omitempty"`
}

// View is what the Updates page shows.
type View struct {
	// Available: the watchdog on the host has written its status.
	Available bool `json:"available"`
	// LastRun is when it last ran.
	LastRun *time.Time `json:"lastRun,omitempty"`
	// RequestsEnabled: the console can file requests to the host.
	RequestsEnabled bool     `json:"requestsEnabled"`
	Settings        Settings `json:"settings"`
	// Applied is what the host reports in force; it differs from Settings
	// until the host has acted on a change.
	Applied   *Switches `json:"applied,omitempty"`
	ReadOnly  bool      `json:"readOnly"`
	Checksums string    `json:"checksums,omitempty"`
	// Banner is the recoveries nobody has acknowledged.
	Banner    []Event   `json:"banner"`
	Events    []Event   `json:"events"`
	Heartbeat Heartbeat `json:"heartbeat"`
}

// hostStatus mirrors the host's watchdog.json.
type hostStatus struct {
	Updated   time.Time `json:"updated"`
	Config    Switches  `json:"config"`
	ReadOnly  bool      `json:"readOnly"`
	Checksums string    `json:"checksums"`
	Events    []struct {
		ID       string    `json:"id"`
		At       time.Time `json:"at"`
		Kind     string    `json:"kind"`
		Severity string    `json:"severity"`
		Service  string    `json:"service"`
		Summary  string    `json:"summary"`
		Recovery bool      `json:"recovery"`
	} `json:"events"`
}

func (s *Service) readStatus() (*hostStatus, error) {
	f, err := os.Open(filepath.Join(s.statusDir, statusFile)) //nolint:gosec // the configured status directory
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	data, err := io.ReadAll(io.LimitReader(f, maxStatusSize))
	if err != nil {
		return nil, err
	}
	var st hostStatus
	if err := json.Unmarshal(data, &st); err != nil {
		return nil, fmt.Errorf("the watchdog's status: %w", err)
	}
	return &st, nil
}

var (
	kindRE = regexp.MustCompile(`^[a-z][a-z0-9_]{0,59}$`)
	uidRE  = regexp.MustCompile(`^[A-Za-z0-9._:+-]{1,200}$`)
)

func clip(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
}

// titles are what a notice says for each kind of event.
var titles = map[string]string{
	"service_restarted":      "The host watchdog restarted a service",
	"service_restart_failed": "The host watchdog could not restart a service",
	"service_gave_up":        "A service stays unhealthy: the host watchdog gave up restarting it",
	"readonly_detected":      "The host's root filesystem is read-only",
	"reboot_blocked":         "The host watchdog did not reboot the host",
	"reboot_requested":       "The host watchdog is rebooting the host",
	"host_restarted":         "The host restarted without a clean stop",
	"integrity_failed":       "PostgreSQL's integrity check found a problem",
	"integrity_ok":           "PostgreSQL's integrity check passed after an unclean stop",
}

// Import reads the watchdog's status and takes in the events it has not seen:
// a row, an audit record done by the watchdog, and, for a recovery that is
// more than information, a platform notice for the notification channels.
func (s *Service) Import(ctx context.Context) error {
	st, err := s.readStatus()
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	now := s.now()
	type fresh struct {
		uid, kind, title, summary string
	}
	var notices []fresh
	for _, e := range st.Events {
		if !uidRE.MatchString(e.ID) || !kindRE.MatchString(e.Kind) || e.At.IsZero() {
			continue
		}
		sev := e.Severity
		if sev != "info" && sev != "warning" && sev != "critical" {
			sev = "info"
		}
		summary := clip(strings.TrimSpace(e.Summary), 1000)
		service := clip(e.Service, 100)
		stale := now.Sub(e.At) > staleEvent
		var inserted bool
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			var id int64
			var ack *time.Time
			var by string
			if stale {
				ack, by = &now, "import"
			}
			err := tx.QueryRow(ctx, `INSERT INTO host_watchdog_events (event_uid, occurred_at, kind, severity, service, summary, recovery, acknowledged_at, acknowledged_by)
				VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) ON CONFLICT (event_uid) DO NOTHING RETURNING id`,
				e.ID, e.At, e.Kind, sev, service, summary, e.Recovery, ack, by).Scan(&id)
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			if err != nil {
				return err
			}
			inserted = true
			return s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("host watchdog"), Action: "host_watchdog." + e.Kind,
				TargetType: "host", TargetID: serviceOrHost(service), Outcome: outcomeOf(sev),
				Details: map[string]any{"severity": sev, "service": service, "summary": summary, "occurredAt": e.At.UTC().Format(time.RFC3339)}})
		})
		if err != nil {
			return err
		}
		if inserted && e.Recovery && sev != "info" && !stale {
			title := titles[e.Kind]
			if title == "" {
				title = "The host watchdog acted"
			}
			notices = append(notices, fresh{e.ID, e.Kind, title, summary})
		}
	}
	for _, n := range notices {
		if s.notices == nil {
			break
		}
		if err := s.notices.RaisePlatformNotice(ctx, NoticeKind, n.uid, n.title, n.summary); err != nil {
			s.log.Warn("the host watchdog's notice was not raised", "event", n.uid, "error", err)
		}
	}
	return s.prune(ctx, now)
}

func serviceOrHost(service string) string {
	if service == "" {
		return "host"
	}
	return service
}

func outcomeOf(sev string) audit.Outcome {
	if sev == "critical" {
		return audit.Failure
	}
	return audit.Success
}

func (s *Service) prune(ctx context.Context, now time.Time) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM host_watchdog_events WHERE occurred_at < $1`, now.Add(-retention))
		return err
	})
}

func (s *Service) loadSettings(ctx context.Context, tx pgx.Tx) (Settings, string, error) {
	var st Settings
	var sealed *string
	var at time.Time
	err := tx.QueryRow(ctx, `SELECT restart_enabled, reboot_enabled, check_enabled, heartbeat_url_sealed, heartbeat_host, updated_at, updated_by
		FROM host_watchdog_settings WHERE id`).Scan(&st.Restart, &st.Reboot, &st.Check, &sealed, &st.HeartbeatHost, &at, &st.UpdatedBy)
	if err != nil {
		return st, "", err
	}
	st.UpdatedAt = &at
	if sealed == nil {
		st.HeartbeatHost = ""
		return st, "", nil
	}
	st.HeartbeatConfigured = true
	return st, *sealed, nil
}

func heartbeatAD() []byte { return []byte("host_watchdog:heartbeat_url") }

// Get is what the Updates page shows.
func (s *Service) Get(ctx context.Context) (View, error) {
	v := View{RequestsEnabled: s.requestsAvailable(), Banner: []Event{}, Events: []Event{}}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		st, _, err := s.loadSettings(ctx, tx)
		if err != nil {
			return err
		}
		v.Settings = st
		for _, q := range []struct {
			into  *[]Event
			where string
		}{
			{&v.Banner, `recovery AND acknowledged_at IS NULL AND severity <> 'info'`},
			{&v.Events, `true`},
		} {
			rows, err := tx.Query(ctx, `SELECT id, occurred_at, kind, severity, service, summary, recovery, acknowledged_at
				FROM host_watchdog_events WHERE `+q.where+` ORDER BY occurred_at DESC, id DESC LIMIT 20`)
			if err != nil {
				return err
			}
			for rows.Next() {
				var e Event
				if err := rows.Scan(&e.ID, &e.At, &e.Kind, &e.Severity, &e.Service, &e.Summary, &e.Recovery, &e.AcknowledgedAt); err != nil {
					rows.Close()
					return err
				}
				*q.into = append(*q.into, e)
			}
			rows.Close()
			if err := rows.Err(); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return v, err
	}
	if st, err := s.readStatus(); err == nil {
		v.Available = true
		v.LastRun = &st.Updated
		v.Applied = &st.Config
		v.ReadOnly, v.Checksums = st.ReadOnly, st.Checksums
	}
	s.mu.Lock()
	v.Heartbeat = s.hb
	s.mu.Unlock()
	return v, nil
}

// UpdateInput changes the settings: a nil field is left as it is. An empty
// HeartbeatURL turns the heartbeat off.
type UpdateInput struct {
	Restart      *bool   `json:"restart"`
	Reboot       *bool   `json:"reboot"`
	Check        *bool   `json:"check"`
	HeartbeatURL *string `json:"heartbeatUrl"`
}

// invalidAddress is a refusal of a heartbeat address, worded for the person
// who typed it and shown as it is.
type invalidAddress string

func (e invalidAddress) Error() string { return string(e) }

// ValidateHeartbeatURL checks a heartbeat address and returns it with its
// host, for display.
func ValidateHeartbeatURL(raw string) (string, string, error) {
	raw = strings.TrimSpace(raw)
	if len(raw) > 2000 {
		return "", "", invalidAddress("The address is longer than 2000 characters.")
	}
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Hostname() == "" {
		return "", "", invalidAddress("Enter a web address that starts with https:// (or http://).")
	}
	if u.User != nil {
		return "", "", invalidAddress("Put no user name or password in the address; use the token the service gives in its path.")
	}
	return raw, u.Host, nil
}

// Update changes the settings, audits it, and asks the host's watchdog to
// follow. stepUp is called when the heartbeat address changes.
func (s *Service) Update(ctx context.Context, actor audit.Actor, in UpdateInput, stepUp func() error) (View, error) {
	var raw, host string
	if in.HeartbeatURL != nil && strings.TrimSpace(*in.HeartbeatURL) != "" {
		var err error
		raw, host, err = ValidateHeartbeatURL(*in.HeartbeatURL)
		if err != nil {
			return View{}, apperr.Invalid("heartbeatUrl", err.Error())
		}
	}
	if in.HeartbeatURL != nil && stepUp != nil {
		if err := stepUp(); err != nil {
			return View{}, err
		}
	}
	var sealed *string
	if raw != "" {
		v, err := s.sealer.Seal([]byte(raw), heartbeatAD())
		if err != nil {
			return View{}, err
		}
		sealed = &v
	}
	var after Settings
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		cur, _, err := s.loadSettings(ctx, tx)
		if err != nil {
			return err
		}
		pick := func(p *bool, old bool) bool {
			if p != nil {
				return *p
			}
			return old
		}
		restart, reboot, check := pick(in.Restart, cur.Restart), pick(in.Reboot, cur.Reboot), pick(in.Check, cur.Check)
		if _, err := tx.Exec(ctx, `UPDATE host_watchdog_settings SET restart_enabled = $1, reboot_enabled = $2, check_enabled = $3, updated_at = now(), updated_by = $4 WHERE id`,
			restart, reboot, check, clip(actor.Label, 320)); err != nil {
			return err
		}
		heartbeat := "unchanged"
		if in.HeartbeatURL != nil {
			if _, err := tx.Exec(ctx, `UPDATE host_watchdog_settings SET heartbeat_url_sealed = $1, heartbeat_host = $2 WHERE id`, sealed, host); err != nil {
				return err
			}
			heartbeat = "cleared"
			if sealed != nil {
				heartbeat = "set"
			}
		}
		after, _, err = s.loadSettings(ctx, tx)
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: actor, Action: "host_watchdog.settings_update", TargetType: "host", TargetID: "watchdog", Outcome: audit.Success,
			Details: map[string]any{"restart": restart, "reboot": reboot, "check": check, "heartbeat": heartbeat, "heartbeatHost": host}})
	})
	if err != nil {
		return View{}, err
	}
	if in.HeartbeatURL != nil {
		s.mu.Lock()
		s.hb = Heartbeat{}
		s.mu.Unlock()
	}
	if err := s.fileRequest(after.Switches, actor.Label); err != nil {
		s.log.Warn("the watchdog's settings could not be filed for the host; the loop tries again", "error", err)
	}
	return s.Get(ctx)
}

// Acknowledge dismisses the banner: every recovery so far.
func (s *Service) Acknowledge(ctx context.Context, actor audit.Actor) error {
	var uids []string
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `UPDATE host_watchdog_events SET acknowledged_at = now(), acknowledged_by = $1
			WHERE recovery AND acknowledged_at IS NULL RETURNING event_uid`, clip(actor.Label, 320))
		if err != nil {
			return err
		}
		for rows.Next() {
			var u string
			if err := rows.Scan(&u); err != nil {
				rows.Close()
				return err
			}
			uids = append(uids, u)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		if len(uids) == 0 {
			return nil
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: actor, Action: "host_watchdog.acknowledged", TargetType: "host", TargetID: "watchdog", Outcome: audit.Success,
			Details: map[string]any{"events": len(uids)}})
	})
	if err != nil {
		return err
	}
	if s.notices != nil {
		for _, u := range uids {
			if err := s.notices.ResolvePlatformNotice(ctx, NoticeKind, u); err != nil {
				s.log.Warn("the host watchdog's notice was not resolved", "event", u, "error", err)
			}
		}
	}
	return nil
}

func (s *Service) requestsAvailable() bool {
	if s.requestsDir == "" {
		return false
	}
	st, err := os.Stat(s.requestsDir)
	return err == nil && st.IsDir()
}

// fileRequest leaves the settings for the host's updater, which writes them
// where the watchdog reads them.
func (s *Service) fileRequest(sw Switches, by string) error {
	if !s.requestsAvailable() {
		return nil
	}
	id := uuid.NewString()
	data, err := json.Marshal(map[string]any{"id": id, "action": "watchdog-config", "restart": sw.Restart, "reboot": sw.Reboot, "check": sw.Check, "by": clip(by, 100)})
	if err != nil {
		return err
	}
	suffix := make([]byte, 6)
	_, _ = rand.Read(suffix)
	path := filepath.Join(s.requestsDir, id+".json")
	tmp := fmt.Sprintf("%s.%x.tmp", path, suffix)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644) //nolint:gosec // root's updater reads it
	if err != nil {
		return err
	}
	if _, err = f.Write(data); err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		_ = os.Remove(tmp)
		return err
	}
	s.mu.Lock()
	s.lastRequest = s.now()
	s.mu.Unlock()
	return os.Rename(tmp, path)
}

// reconcile files the settings again when the host reports others in force,
// at most every two minutes: a request lost, a host set up again, a watchdog
// installed by an upgrade after the settings were made.
func (s *Service) reconcile(ctx context.Context) {
	st, err := s.readStatus()
	if err != nil {
		return
	}
	var cur Settings
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		cur, _, err = s.loadSettings(ctx, tx)
		return err
	}); err != nil {
		return
	}
	if st.Config == cur.Switches {
		return
	}
	s.mu.Lock()
	recent := s.now().Sub(s.lastRequest) < refile
	s.mu.Unlock()
	if recent {
		return
	}
	if err := s.fileRequest(cur.Switches, "the console"); err != nil {
		s.log.Warn("the watchdog's settings could not be filed for the host", "error", err)
	}
}

// Ping calls the heartbeat address once, if there is one, and records how it
// went. It does nothing when the database does not answer: a server that
// cannot reach its database is down, and the service outside must notice.
func (s *Service) Ping(ctx context.Context) {
	if err := s.db.Ping(ctx); err != nil {
		return
	}
	var sealed string
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		_, v, err := s.loadSettings(ctx, tx)
		sealed = v
		return err
	}); err != nil || sealed == "" {
		return
	}
	s.call(ctx, sealed)
}

func (s *Service) call(ctx context.Context, sealed string) {
	record := func(err error) {
		at := s.now()
		hb := Heartbeat{At: &at, OK: err == nil}
		if err != nil {
			hb.Error = clip(redact(err.Error()), 300)
		}
		s.mu.Lock()
		s.hb = hb
		s.mu.Unlock()
	}
	raw, err := s.sealer.Open(sealed, heartbeatAD())
	if err != nil {
		record(errors.New("the stored address cannot be opened"))
		return
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, string(raw), nil)
	if err != nil {
		record(errors.New("the address is not valid"))
		return
	}
	req.Header.Set("User-Agent", "EasyRMM-heartbeat")
	resp, err := s.client.Do(req)
	if err != nil {
		record(err)
		return
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	_ = resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		record(fmt.Errorf("the address answered %d", resp.StatusCode))
		return
	}
	record(nil)
}

// redact removes the address from a transport error: it can hold a token.
func redact(msg string) string {
	if i := strings.Index(msg, "http"); i >= 0 {
		if j := strings.Index(msg[i:], `"`); j > 0 {
			msg = msg[:i] + "<address>" + msg[i+j:]
		}
	}
	return msg
}

// Run imports the watchdog's events and sets its switches right every 30
// seconds, and calls the heartbeat every minute, until ctx ends.
func (s *Service) Run(ctx context.Context) {
	imp := time.NewTicker(importEvery)
	beat := time.NewTicker(heartbeatEvery)
	defer imp.Stop()
	defer beat.Stop()
	step := func() {
		if err := s.Import(ctx); err != nil && ctx.Err() == nil {
			s.log.Warn("the host watchdog's events could not be imported", "error", err)
		}
		s.reconcile(ctx)
	}
	step()
	for {
		select {
		case <-ctx.Done():
			return
		case <-imp.C:
			step()
		case <-beat.C:
			s.Ping(ctx)
		}
	}
}

// TestHeartbeat calls the stored address now and says how it went.
func (s *Service) TestHeartbeat(ctx context.Context) (Heartbeat, error) {
	var sealed string
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		_, v, err := s.loadSettings(ctx, tx)
		sealed = v
		return err
	}); err != nil {
		return Heartbeat{}, err
	}
	if sealed == "" {
		return Heartbeat{}, apperr.Conflict("heartbeat_not_set", "There is no heartbeat address to call. Enter one first.")
	}
	s.call(ctx, sealed)
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.hb, nil
}
