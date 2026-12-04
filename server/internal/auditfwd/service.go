package auditfwd

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"log/slog"
	"net"
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// lockForward keeps two servers on one database from forwarding the audit log
// at once, and changes to a destination from landing in the middle of a batch.
const lockForward = 6107215593021

const (
	// BatchSize is how many records one round sends.
	BatchSize = 500
	// PollInterval is how often the forwarder looks for new records.
	PollInterval = 2 * time.Second
	maxBackoff   = time.Minute
	// countCap bounds the backlog count shown in the console.
	countCap = 100_000
	// MaxDestinations bounds the list.
	MaxDestinations = 50
)

// keyAD binds the sealed client key to its column.
var keyAD = []byte("syslog_destinations.client_key")

// Notices raises and resolves the console's alerts about a failing
// destination (ADR-0053's notices).
type Notices interface {
	Raise(ctx context.Context, org *uuid.UUID, kind, subject, title, detail string) error
	Resolve(ctx context.Context, org *uuid.UUID, kind, subject string) error
}

// Service forwards the audit log and device logs to the list of syslog
// destinations, and manages the list (ADR-0023, ADR-0060).
type Service struct {
	db       *database.DB
	audit    *audit.Logger
	sealer   *secrets.Sealer
	hostname string
	version  string
	log      *slog.Logger

	logs    LogSource
	notices Notices
	now     func() time.Time
	// environment is the address policy's view of the server's networks, for
	// organizations' destinations.
	environment *addrpolicy.Environment

	mu      sync.Mutex
	conns   map[uuid.UUID]*destConn
	failing map[uuid.UUID]string
}

// destConn is an open connection to a destination, kept while its settings
// are unchanged.
type destConn struct {
	c   *conn
	key string
}

// New returns a Service. hostname is sent as each audit message's HOSTNAME:
// the server's public name.
func New(db *database.DB, auditLog *audit.Logger, sealer *secrets.Sealer, hostname, version string, log *slog.Logger) *Service {
	return &Service{db: db, audit: auditLog, sealer: sealer, hostname: hostname, version: version, log: log,
		now: time.Now, conns: map[uuid.UUID]*destConn{}, failing: map[uuid.UUID]string{}}
}

// SetEnvironment gives the organization policy its view of the server's own
// networks, addresses and names (ADR-0053).
func (s *Service) SetEnvironment(e *addrpolicy.Environment) { s.environment = e }

// SetNotices has failing destinations raise console alerts.
func (s *Service) SetNotices(n Notices) { s.notices = n }

// Owner says whose destinations a call is about: the platform's (no
// organization) or one organization's own.
type Owner struct{ Organization uuid.UUID }

// Platform reports whether the owner is the platform.
func (o Owner) Platform() bool { return o.Organization == uuid.Nil }

func (o Owner) arg() any {
	if o.Platform() {
		return nil
	}
	return o.Organization
}

// Settings is a destination and its state, as the console shows it. The client
// key is never returned.
type Settings struct {
	ID             uuid.UUID  `json:"id"`
	Name           string     `json:"name"`
	OrganizationID *uuid.UUID `json:"organizationId,omitempty"`
	Enabled        bool       `json:"enabled"`
	Transport      string     `json:"transport"`
	Host           string     `json:"host"`
	Port           int        `json:"port"`
	Facility       int        `json:"facility"`
	CACert         string     `json:"caCert"`
	ClientCert     string     `json:"clientCert"`
	ClientKeySet   bool       `json:"clientKeySet"`
	CarriesAudit   bool       `json:"carriesAudit"`
	CarriesLogs    bool       `json:"carriesLogs"`
	// Device logs: the organizations and sources carried (none listed is
	// all), the facility, and whether sensitive fields go.
	LogOrganizations []uuid.UUID `json:"logOrganizations"`
	LogSources       []string    `json:"logSources"`
	LogFacility      int         `json:"logFacility"`
	LogSensitive     bool        `json:"logSensitive"`
	// PrivateApproved is a super administrator's approval of an
	// organization's destination on a private address.
	PrivateApproved bool       `json:"privateApproved"`
	Hostname        string     `json:"hostname"`
	CreatedAt       time.Time  `json:"createdAt"`
	UpdatedAt       *time.Time `json:"updatedAt,omitempty"`
	UpdatedBy       string     `json:"updatedBy,omitempty"`
	Status          Status     `json:"status"`
}

// Status is how far forwarding to a destination has got.
type Status struct {
	LastID      int64      `json:"lastId"`
	LastSentAt  *time.Time `json:"lastSentAt,omitempty"`
	LastError   string     `json:"lastError,omitempty"`
	LastErrorAt *time.Time `json:"lastErrorAt,omitempty"`
	// FailingSince is when delivery began failing without a success since;
	// 15 minutes of it raises the console alert.
	FailingSince *time.Time `json:"failingSince,omitempty"`
	// Backlog counts audit records not yet forwarded, up to 100,000
	// (BacklogMore when there are more); OldestPendingAt is the oldest one's
	// time. Only for a destination carrying the audit log.
	Backlog         int64      `json:"backlog"`
	BacklogMore     bool       `json:"backlogMore"`
	OldestPendingAt *time.Time `json:"oldestPendingAt,omitempty"`
	// Stored counts every record in the log the same way, for the choice of
	// where forwarding starts.
	Stored     int64 `json:"stored"`
	StoredMore bool  `json:"storedMore"`
	// Stopping is forwarding that was turned off still delivering the
	// records up to the change that turned it off.
	Stopping bool `json:"stopping"`
	// Logs: where device log forwarding stands. LogsSince says from when a
	// destination without a position started; GapEvents the events it
	// missed that the store no longer held, at LogsGapAt.
	LogsLastSentAt *time.Time `json:"logsLastSentAt,omitempty"`
	LogsSince      *time.Time `json:"logsSince,omitempty"`
	GapEvents      int64      `json:"gapEvents"`
	GapAt          *time.Time `json:"gapAt,omitempty"`
}

// Input is a destination to create, a change to one, or the settings to test.
type Input struct {
	Name       string `json:"name"`
	Enabled    bool   `json:"enabled"`
	Transport  string `json:"transport"`
	Host       string `json:"host"`
	Port       int    `json:"port"`
	Facility   int    `json:"facility"`
	CACert     string `json:"caCert"`
	ClientCert string `json:"clientCert"`
	// ClientKey is write-only. Left empty, the stored key is kept as long as
	// the certificate is unchanged.
	ClientKey string `json:"clientKey"`
	// CarriesAudit and CarriesLogs say what it carries; at least one. An
	// organization's own destination carries its device logs only.
	CarriesAudit     bool        `json:"carriesAudit"`
	CarriesLogs      bool        `json:"carriesLogs"`
	LogOrganizations []uuid.UUID `json:"logOrganizations"`
	LogSources       []string    `json:"logSources"`
	LogFacility      int         `json:"logFacility"`
	// LogSensitive is a pointer so that leaving it out keeps the default, yes.
	LogSensitive *bool `json:"logSensitive"`
	// StartFrom moves where audit forwarding resumes: "now" skips the records
	// already in the log, "beginning" sends all of them. Empty keeps the
	// position (a new destination starts at the beginning).
	StartFrom string `json:"startFrom"`
}

// row is a stored destination.
type row struct {
	id                            uuid.UUID
	org                           *uuid.UUID
	name                          string
	enabled                       bool
	transport, host               string
	port, facility                int
	caCert, clientCert, sealedKey string
	carriesAudit, carriesLogs     bool
	logOrgs                       []uuid.UUID
	logSources                    []string
	logFacility                   int
	logSensitive, privateApproved bool
	approvedPrefixes              []string
	lastID, drainUntil            int64
	posKind                       string
	posXID, posID                 int64
	logsStore                     string
	logsSince                     *time.Time
	gapEvents                     int64
	gapAt                         *time.Time
	lastSentAt, logsLastSentAt    *time.Time
	lastErrorAt, failingSince     *time.Time
	lastError                     string
	failingAlerted                bool
	createdAt, updatedAt          time.Time
	updatedBy                     *string
}

const rowColumns = `d.id, d.organization_id, d.name, d.enabled, d.transport, d.host, d.port, d.facility, d.ca_cert, d.client_cert,
	d.client_key_sealed, d.carries_audit, d.carries_logs, d.log_organizations, d.log_sources, d.log_facility, d.log_sensitive,
	d.private_approved, d.approved_prefixes, d.last_id, d.drain_until, d.logs_pos_kind, d.logs_pos_xid, d.logs_pos_id, d.logs_store, d.logs_since,
	d.logs_gap_events, d.logs_gap_at, d.last_sent_at, d.logs_last_sent_at, d.last_error, d.last_error_at, d.failing_since,
	d.failing_alerted, d.created_at, d.updated_at, u.email`

func scanRow(r pgx.Row) (*row, error) {
	var x row
	err := r.Scan(&x.id, &x.org, &x.name, &x.enabled, &x.transport, &x.host, &x.port, &x.facility, &x.caCert, &x.clientCert,
		&x.sealedKey, &x.carriesAudit, &x.carriesLogs, &x.logOrgs, &x.logSources, &x.logFacility, &x.logSensitive,
		&x.privateApproved, &x.approvedPrefixes, &x.lastID, &x.drainUntil, &x.posKind, &x.posXID, &x.posID, &x.logsStore, &x.logsSince,
		&x.gapEvents, &x.gapAt, &x.lastSentAt, &x.logsLastSentAt, &x.lastError, &x.lastErrorAt, &x.failingSince,
		&x.failingAlerted, &x.createdAt, &x.updatedAt, &x.updatedBy)
	return &x, err
}

const rowFrom = ` FROM syslog_destinations d LEFT JOIN users u ON u.id = d.updated_by`

func (r *row) destination(sealer *secrets.Sealer) (Destination, error) {
	d := Destination{Transport: r.transport, Host: r.host, Port: r.port, CACert: r.caCert, ClientCert: r.clientCert}
	if r.sealedKey != "" {
		key, err := sealer.Open(r.sealedKey, keyAD)
		if err != nil {
			return d, errors.New("the stored client key cannot be opened with this server's secret key; enter it again")
		}
		d.ClientKey = key
	}
	return d, nil
}

// stopping reports whether audit forwarding was turned off and still has
// records to deliver up to the change.
func (r *row) stopping() bool { return r.carriesAudit && !r.enabled && r.lastID < r.drainUntil }

// owned says whether the row belongs to o.
func (r *row) owned(o Owner) bool {
	if o.Platform() {
		return r.org == nil
	}
	return r.org != nil && *r.org == o.Organization
}

func loadRow(ctx context.Context, tx pgx.Tx, id uuid.UUID, lock bool) (*row, error) {
	q := `SELECT ` + rowColumns + rowFrom + ` WHERE d.id = $1`
	if lock {
		q += ` FOR UPDATE OF d`
	}
	r, err := scanRow(tx.QueryRow(ctx, q, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return r, err
}

func (s *Service) settings(ctx context.Context, tx pgx.Tx, r *row) (Settings, error) {
	out := Settings{
		ID: r.id, Name: r.name, OrganizationID: r.org, Enabled: r.enabled, Transport: r.transport, Host: r.host, Port: r.port,
		Facility: r.facility, CACert: r.caCert, ClientCert: r.clientCert, ClientKeySet: r.sealedKey != "",
		CarriesAudit: r.carriesAudit, CarriesLogs: r.carriesLogs, LogOrganizations: nonNilIDs(r.logOrgs), LogSources: nonNil(r.logSources),
		LogFacility: r.logFacility, LogSensitive: r.logSensitive, PrivateApproved: r.privateApproved,
		Hostname: headerField(s.hostname, 255), CreatedAt: r.createdAt, UpdatedAt: &r.updatedAt,
		Status: Status{LastID: r.lastID, LastSentAt: r.lastSentAt, LastError: r.lastError, LastErrorAt: r.lastErrorAt,
			FailingSince: r.failingSince, Stopping: r.stopping(), LogsLastSentAt: r.logsLastSentAt, GapEvents: r.gapEvents, GapAt: r.gapAt},
	}
	if r.posKind == posHorizon {
		out.Status.LogsSince = r.logsSince
	}
	if r.updatedBy != nil {
		out.UpdatedBy = *r.updatedBy
	}
	if !r.carriesAudit {
		return out, nil
	}
	var err error
	if out.Status.Backlog, out.Status.BacklogMore, err = countAfter(ctx, tx, r.lastID); err != nil {
		return out, err
	}
	if out.Status.Stored, out.Status.StoredMore, err = countAfter(ctx, tx, 0); err != nil {
		return out, err
	}
	err = tx.QueryRow(ctx, `SELECT occurred_at FROM audit_log WHERE id > $1 ORDER BY id LIMIT 1`, r.lastID).Scan(&out.Status.OldestPendingAt)
	if errors.Is(err, pgx.ErrNoRows) {
		err = nil
	}
	return out, err
}

func nonNil(l []string) []string {
	if l == nil {
		return []string{}
	}
	return l
}

func nonNilIDs(l []uuid.UUID) []uuid.UUID {
	if l == nil {
		return []uuid.UUID{}
	}
	return l
}

// List returns the owner's destinations, oldest first.
func (s *Service) List(ctx context.Context, o Owner) ([]Settings, error) {
	return s.list(ctx, `d.organization_id IS NOT DISTINCT FROM $1`, o.arg())
}

// ListOrganizationOwned returns every organization's own destinations, for a
// super administrator to approve private addresses.
func (s *Service) ListOrganizationOwned(ctx context.Context) ([]Settings, error) {
	return s.list(ctx, `d.organization_id IS NOT NULL AND $1::uuid IS NULL`, nil)
}

func (s *Service) list(ctx context.Context, where string, arg any) ([]Settings, error) {
	out := []Settings{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+rowColumns+rowFrom+` WHERE `+where+` ORDER BY d.created_at, d.id`, arg)
		if err != nil {
			return err
		}
		var rs []*row
		for rows.Next() {
			r, err := scanRow(rows)
			if err != nil {
				rows.Close()
				return err
			}
			rs = append(rs, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, r := range rs {
			st, err := s.settings(ctx, tx, r)
			if err != nil {
				return err
			}
			out = append(out, st)
		}
		return nil
	})
	return out, err
}

// Get returns one destination of the owner.
func (s *Service) Get(ctx context.Context, o Owner, id uuid.UUID) (Settings, error) {
	var out Settings
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := loadRow(ctx, tx, id, false)
		if err != nil {
			return err
		}
		if r == nil || !r.owned(o) {
			return apperr.NotFound()
		}
		out, err = s.settings(ctx, tx, r)
		return err
	})
	return out, err
}

func countAfter(ctx context.Context, tx pgx.Tx, after int64) (int64, bool, error) {
	var n int64
	err := tx.QueryRow(ctx, `SELECT count(*) FROM (SELECT 1 FROM audit_log WHERE id > $1 LIMIT $2) s`, after, countCap+1).Scan(&n)
	if n > countCap {
		return countCap, true, err
	}
	return n, false, err
}

var hostLabel = regexp.MustCompile(`^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$`)

// validHost accepts an IP address or a DNS name.
func validHost(h string) bool {
	if _, err := netip.ParseAddr(h); err == nil {
		return true
	}
	if len(h) > 253 {
		return false
	}
	for _, l := range strings.Split(strings.TrimSuffix(h, "."), ".") {
		if !hostLabel.MatchString(l) {
			return false
		}
	}
	return true
}

var sourceName = regexp.MustCompile(`^[a-z0-9][a-z0-9_.-]{0,63}$`)

// check validates in and works out the destination, using the stored key
// when the certificate is unchanged and no key was given. An organization's
// own destination carries its device logs only, of its own organization.
func (s *Service) check(in *Input, stored *row, o Owner) (Destination, error) {
	f := apperr.Fields{}
	in.Name = strings.TrimSpace(in.Name)
	in.Transport = strings.ToLower(strings.TrimSpace(in.Transport))
	in.Host = strings.TrimSpace(in.Host)
	in.CACert, in.ClientCert, in.ClientKey = strings.TrimSpace(in.CACert), strings.TrimSpace(in.ClientCert), strings.TrimSpace(in.ClientKey)
	if strings.HasPrefix(in.Host, "[") && strings.HasSuffix(in.Host, "]") {
		in.Host = in.Host[1 : len(in.Host)-1]
	}
	if in.Facility == 0 {
		in.Facility = DefaultFacility
	}
	if in.LogFacility == 0 {
		in.LogFacility = DefaultLogFacility
	}
	if !o.Platform() {
		in.CarriesAudit, in.CarriesLogs = false, true
		in.LogOrganizations = []uuid.UUID{o.Organization}
	}
	f.Check(len([]rune(in.Name)) >= 1 && len([]rune(in.Name)) <= 80, "name", "is required, at most 80 characters")
	f.Check(in.Transport == UDP || in.Transport == TCP || in.Transport == TLS || in.Transport == RELP || in.Transport == RELPS, "transport", "must be udp, tcp, tls, relp or relps")
	switch {
	case in.Host == "":
		f.Add("host", "is required")
	case !validHost(in.Host):
		f.Add("host", "must be a host name or an IP address, without a scheme or port")
	}
	f.Check(in.Port >= 1 && in.Port <= 65535, "port", "must be between 1 and 65535")
	f.Check(slices.Contains(Facilities, in.Facility), "facility", "must be auth (4), authpriv (10), log audit (13) or local0 to local7 (16 to 23)")
	f.Check(slices.Contains(Facilities, in.LogFacility), "logFacility", "must be auth (4), authpriv (10), log audit (13) or local0 to local7 (16 to 23)")
	f.Check(in.CarriesAudit || in.CarriesLogs, "carriesAudit", "choose what it carries: the audit log, device logs, or both")
	f.Check(in.Transport != UDP || !in.CarriesLogs, "transport", "UDP carries the audit log only: a device log event can be larger than a datagram")
	f.Check(in.StartFrom == "" || in.StartFrom == "now" || in.StartFrom == "beginning", "startFrom", "must be now or beginning")
	f.Check(len(in.LogOrganizations) <= 500, "logOrganizations", "lists at most 500 organizations")
	f.Check(len(in.LogSources) <= 60, "logSources", "lists at most 60 sources")
	for _, src := range in.LogSources {
		f.Check(sourceName.MatchString(src), "logSources", "has a source name that is not valid")
	}
	if in.Transport != TLS && in.Transport != RELPS {
		f.Check(in.CACert == "", "caCert", "is used only with TLS and RELP over TLS")
		f.Check(in.ClientCert == "" && in.ClientKey == "", "clientCert", "is used only with TLS and RELP over TLS")
	}
	if len(in.CACert) > 65536 || len(in.ClientCert) > 65536 || len(in.ClientKey) > 65536 {
		f.Add("caCert", "certificates and keys must be under 64 KiB")
	}
	if in.CACert != "" && !x509.NewCertPool().AppendCertsFromPEM([]byte(in.CACert)) {
		f.Add("caCert", "must be one or more PEM certificates (-----BEGIN CERTIFICATE-----)")
	}
	d := Destination{Transport: in.Transport, Host: in.Host, Port: in.Port, CACert: in.CACert, ClientCert: in.ClientCert}
	switch {
	case in.ClientCert == "" && in.ClientKey != "":
		f.Add("clientCert", "is required with a client key")
	case in.ClientCert == "":
	case in.ClientKey != "":
		d.ClientKey = []byte(in.ClientKey)
	case stored != nil && stored.sealedKey != "" && stored.clientCert == in.ClientCert:
		key, err := s.sealer.Open(stored.sealedKey, keyAD)
		if err != nil {
			f.Add("clientKey", "the stored key cannot be opened with this server's secret key; paste it again")
		}
		d.ClientKey = key
	default:
		f.Add("clientKey", "is required with a client certificate")
	}
	if in.ClientCert != "" && len(d.ClientKey) > 0 {
		if block, _ := pem.Decode(d.ClientKey); block != nil && strings.Contains(block.Type, "ENCRYPTED") {
			f.Add("clientKey", "must not be encrypted with a passphrase")
		} else if _, err := tls.X509KeyPair([]byte(in.ClientCert), d.ClientKey); err != nil {
			f.Add("clientKey", "does not match the client certificate, or one of them is not PEM")
		}
	}
	return d, f.Err()
}

// Create adds a destination to the owner's list.
func (s *Service) Create(ctx context.Context, actor audit.Actor, o Owner, in Input) (Settings, error) {
	var id uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(lockForward)); err != nil {
			return err
		}
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM syslog_destinations WHERE organization_id IS NOT DISTINCT FROM $1`, o.arg()).Scan(&n); err != nil {
			return err
		}
		if n >= MaxDestinations {
			return apperr.Conflict("too_many_destinations", "The list is full: remove a destination first.")
		}
		d, err := s.check(&in, nil, o)
		if err != nil {
			return err
		}
		if err := s.guardAddress(o, d, nil); err != nil {
			return err
		}
		sealed := ""
		if in.ClientCert != "" {
			if sealed, err = s.sealer.Seal(d.ClientKey, keyAD); err != nil {
				return err
			}
		}
		lastID := int64(0)
		if in.StartFrom == "now" {
			if err := tx.QueryRow(ctx, `SELECT coalesce(max(id), 0) FROM audit_log`).Scan(&lastID); err != nil {
				return err
			}
		}
		var updatedBy *uuid.UUID
		if actor.ID != uuid.Nil {
			updatedBy = &actor.ID
		}
		sens := in.LogSensitive == nil || *in.LogSensitive
		err = tx.QueryRow(ctx, `
			INSERT INTO syslog_destinations (organization_id, name, enabled, transport, host, port, facility, ca_cert, client_cert,
				client_key_sealed, carries_audit, carries_logs, log_organizations, log_sources, log_facility, log_sensitive,
				last_id, updated_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18) RETURNING id`,
			o.arg(), in.Name, in.Enabled, in.Transport, in.Host, in.Port, in.Facility, in.CACert, in.ClientCert, sealed,
			in.CarriesAudit, in.CarriesLogs, orEmptyIDs(in.LogOrganizations), orEmpty(in.LogSources), in.LogFacility, sens,
			lastID, updatedBy).Scan(&id)
		if err != nil {
			return mapNameConflict(err)
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: actor, Action: "syslog_destination.create", TargetType: "syslog_destination", TargetID: id.String(),
			OrganizationID: o.orgPtr(), Outcome: audit.Success, Details: details(in, d, lastID),
		})
	})
	if err != nil {
		return Settings{}, err
	}
	return s.Get(ctx, o, id)
}

func (o Owner) orgPtr() uuid.UUID { return o.Organization }

func details(in Input, d Destination, lastID int64) map[string]any {
	m := map[string]any{
		"name": in.Name, "enabled": in.Enabled, "transport": in.Transport, "host": in.Host, "port": in.Port,
		"facility": in.Facility, "caCert": in.CACert != "", "clientCert": in.ClientCert != "",
		"carriesAudit": in.CarriesAudit, "carriesLogs": in.CarriesLogs,
	}
	if in.CarriesLogs {
		m["logOrganizations"], m["logSources"], m["logFacility"] = len(in.LogOrganizations), in.LogSources, in.LogFacility
		m["logSensitive"] = in.LogSensitive == nil || *in.LogSensitive
	}
	if in.StartFrom != "" {
		m["startFrom"] = in.StartFrom
		m["position"] = lastID
	}
	return m
}

func orEmpty(l []string) []string {
	if l == nil {
		return []string{}
	}
	return l
}

func orEmptyIDs(l []uuid.UUID) []uuid.UUID {
	if l == nil {
		return []uuid.UUID{}
	}
	return l
}

func mapNameConflict(err error) error {
	if strings.Contains(err.Error(), "syslog_destinations_name") {
		return apperr.Conflict("name_in_use", "Another destination has that name.")
	}
	return err
}

// Update changes a destination and records the change in the audit log.
func (s *Service) Update(ctx context.Context, actor audit.Actor, o Owner, id uuid.UUID, in Input) (Settings, error) {
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		// Wait for a batch in flight, so the position set here is not
		// overwritten by its end.
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(lockForward)); err != nil {
			return err
		}
		stored, err := loadRow(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if stored == nil || !stored.owned(o) {
			return apperr.NotFound()
		}
		d, err := s.check(&in, stored, o)
		if err != nil {
			return err
		}
		moved := stored.transport != in.Transport || stored.host != in.Host || stored.port != in.Port ||
			stored.caCert != in.CACert || stored.clientCert != in.ClientCert || in.ClientKey != ""
		// An approval covers the address it was given for.
		var covered []string
		if stored.privateApproved && !moved {
			covered = stored.approvedPrefixes
		}
		if err := s.guardAddress(o, d, covered); err != nil {
			return err
		}
		sealed := ""
		switch {
		case in.ClientCert == "":
		case in.ClientKey == "":
			sealed = stored.sealedKey // checked above: unchanged certificate
		default:
			if sealed, err = s.sealer.Seal(d.ClientKey, keyAD); err != nil {
				return err
			}
		}
		lastID := stored.lastID
		switch in.StartFrom {
		case "now":
			if err := tx.QueryRow(ctx, `SELECT coalesce(max(id), 0) FROM audit_log`).Scan(&lastID); err != nil {
				return err
			}
		case "beginning":
			lastID = 0
		}
		var updatedBy *uuid.UUID
		if actor.ID != uuid.Nil {
			updatedBy = &actor.ID
		}
		sens := stored.logSensitive
		if in.LogSensitive != nil {
			sens = *in.LogSensitive
		}
		approved := stored.privateApproved && !moved
		prefixes := orEmpty(covered)
		if _, err := tx.Exec(ctx, `
			UPDATE syslog_destinations SET name = $2, enabled = $3, transport = $4, host = $5, port = $6, facility = $7,
				ca_cert = $8, client_cert = $9, client_key_sealed = $10, carries_audit = $11, carries_logs = $12,
				log_organizations = $13, log_sources = $14, log_facility = $15, log_sensitive = $16, private_approved = $17,
				last_id = $18, updated_at = now(), updated_by = $19,
				last_error = CASE WHEN $20 THEN '' ELSE last_error END,
				last_error_at = CASE WHEN $20 THEN NULL ELSE last_error_at END,
				approved_prefixes = $21
			WHERE id = $1`,
			id, in.Name, in.Enabled, in.Transport, in.Host, in.Port, in.Facility, in.CACert, in.ClientCert, sealed,
			in.CarriesAudit, in.CarriesLogs, orEmptyIDs(in.LogOrganizations), orEmpty(in.LogSources), in.LogFacility, sens, approved,
			lastID, updatedBy, moved, prefixes); err != nil {
			return mapNameConflict(err)
		}
		// A destination that starts carrying device logs, or moves, starts at
		// the horizon: it says from when.
		if in.CarriesLogs && (!stored.carriesLogs || moved) {
			if _, err := tx.Exec(ctx, `UPDATE syslog_destinations SET logs_pos_kind = '', logs_pos_xid = 0, logs_pos_id = 0, logs_since = NULL
				WHERE id = $1`, id); err != nil {
				return err
			}
		}
		if err := s.audit.Write(ctx, tx, audit.Event{
			Actor: actor, Action: "syslog_destination.update", TargetType: "syslog_destination", TargetID: id.String(),
			OrganizationID: o.orgPtr(), Outcome: audit.Success, Details: details(in, d, lastID),
		}); err != nil {
			return err
		}
		// Turning audit forwarding off is itself forwarded, with everything
		// before it: a collector that stops hearing from EasyRMM learns why.
		// This transaction holds the audit log's append lock, so the newest
		// record is the one just written.
		drain := `UPDATE syslog_destinations SET drain_until = 0 WHERE id = $1`
		if stored.carriesAudit && stored.enabled && (!in.Enabled || !in.CarriesAudit) {
			drain = `UPDATE syslog_destinations SET drain_until = (SELECT coalesce(max(id), 0) FROM audit_log) WHERE id = $1`
		}
		_, err = tx.Exec(ctx, drain, id)
		return err
	})
	if err != nil {
		return Settings{}, err
	}
	s.dropConn(id)
	return s.Get(ctx, o, id)
}

// Approve records a super administrator's approval of an organization's
// destination on a private address (slice 10).
func (s *Service) Approve(ctx context.Context, actor audit.Actor, id uuid.UUID, approved bool) (Settings, error) {
	var org uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := loadRow(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if r == nil || r.org == nil {
			return apperr.NotFound()
		}
		org = *r.org
		covered := []string{}
		if approved {
			if covered, err = resolveApproval(r.host); err != nil {
				return err
			}
			// Every address the approval would cover must be one an approval can allow.
			env := s.env()
			for _, c := range covered {
				a := netip.MustParseAddr(c)
				if why := addrpolicy.Refuse(&env, addrpolicy.Organization, a, []netip.Prefix{netip.PrefixFrom(a, a.BitLen())}); why != "" {
					return apperr.Invalid("host", "No approval can allow "+a.String()+": "+why)
				}
			}
		}
		if _, err := tx.Exec(ctx, `UPDATE syslog_destinations SET private_approved = $2, approved_prefixes = $3, updated_at = now() WHERE id = $1`, id, approved, covered); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: actor, Action: "syslog_destination.approve_private", TargetType: "syslog_destination", TargetID: id.String(),
			OrganizationID: org, Outcome: audit.Success, Details: map[string]any{"approved": approved, "host": r.host, "port": r.port, "addresses": covered},
		})
	})
	if err != nil {
		return Settings{}, err
	}
	return s.Get(ctx, Owner{Organization: org}, id)
}

// Delete removes a destination. Its device log position is kept for seven days
// so that one a rollback brings back continues where it stopped; the audit
// log's is gone with it, as before.
func (s *Service) Delete(ctx context.Context, actor audit.Actor, o Owner, id uuid.UUID) error {
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(lockForward)); err != nil {
			return err
		}
		r, err := loadRow(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if r == nil || !r.owned(o) {
			return apperr.NotFound()
		}
		if _, err := tx.Exec(ctx, `DELETE FROM syslog_destinations WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: actor, Action: "syslog_destination.delete", TargetType: "syslog_destination", TargetID: id.String(),
			OrganizationID: o.orgPtr(), Outcome: audit.Success,
			Details: map[string]any{"name": r.name, "host": r.host, "port": r.port, "carriesAudit": r.carriesAudit, "carriesLogs": r.carriesLogs},
		})
	})
	if err == nil {
		s.dropConn(id)
		s.clearFailing(ctx, id, o)
	}
	return err
}

// StopForwarding turns forwarding off with nothing left to deliver, for a
// test restore (ADR-0062): `easyrmm-server audit stop-forwarding`, run before
// the server starts. Unlike the console's off, it does not deliver its own
// record first. It records the change as audit_forwarding.update by the
// system actor, and reports false when forwarding is not set up. conn must be
// the database's owner.
//
// A restored database takes no record until its restore is recorded, so this
// makes the start-time check first, as the server does (audit.CheckStart):
// the restore record comes before this one. Nothing is forwarded either way,
// since the server is not running.
func StopForwarding(ctx context.Context, conn *pgx.Conn) (bool, error) {
	if _, err := audit.CheckStart(ctx, conn, slog.Default()); err != nil {
		return false, err
	}
	tx, err := conn.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(context.WithoutCancel(ctx)) }()
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(lockForward)); err != nil {
		return false, err
	}
	rows, err := tx.Query(ctx, `UPDATE syslog_destinations SET enabled = false, drain_until = 0, updated_at = now()
		WHERE enabled OR drain_until <> 0 RETURNING id, host, port`)
	if err != nil {
		return false, err
	}
	type stopped struct {
		id   uuid.UUID
		host string
		port int
	}
	var all []stopped
	for rows.Next() {
		var d stopped
		if err := rows.Scan(&d.id, &d.host, &d.port); err != nil {
			rows.Close()
			return false, err
		}
		all = append(all, d)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return false, err
	}
	if len(all) == 0 {
		return false, nil
	}
	for _, d := range all {
		if err := audit.New(nil, nil).Write(ctx, tx, audit.Event{
			Actor: audit.SystemActor("audit stop-forwarding"), Action: "syslog_destination.update", TargetType: "syslog_destination", TargetID: d.id.String(),
			Outcome: audit.Success,
			Details: map[string]any{"enabled": false, "host": net.JoinHostPort(d.host, strconv.Itoa(d.port)), "stoppedBy": "audit stop-forwarding"},
		}); err != nil {
			return false, err
		}
	}
	return true, tx.Commit(ctx)
}

// TestResult is the outcome of a test message.
type TestResult struct {
	OK      bool   `json:"ok"`
	Message string `json:"message"`
}

// Test sends one message to the destination in in (saved or not; id names the
// saved one whose stored key a blank key means, or is uuid.Nil) and records
// the attempt in the audit log.
func (s *Service) Test(ctx context.Context, actor audit.Actor, o Owner, id uuid.UUID, in Input) (TestResult, error) {
	var stored *row
	if id != uuid.Nil {
		if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			var err error
			stored, err = loadRow(ctx, tx, id, false)
			return err
		}); err != nil {
			return TestResult{}, err
		}
		if stored == nil || !stored.owned(o) {
			return TestResult{}, apperr.NotFound()
		}
	}
	if in.Name == "" {
		in.Name = "test"
	}
	if !in.CarriesAudit && !in.CarriesLogs {
		in.CarriesAudit = true
	}
	d, err := s.check(&in, stored, o)
	if err != nil {
		return TestResult{}, err
	}
	var covered []string
	if stored != nil && stored.privateApproved && stored.host == d.Host && stored.port == d.Port {
		covered = stored.approvedPrefixes
	}
	if err := s.guardAddress(o, d, covered); err != nil {
		return TestResult{}, err
	}
	d.Strict = s.strict(!o.Platform(), covered)
	facility := in.Facility
	if !in.CarriesAudit {
		facility = in.LogFacility
	}
	res := s.sendTest(ctx, d, facility, actor)
	if id != uuid.Nil {
		if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return recordDelivery(ctx, tx, id, "test", res.OK, 0, res.Message)
		}); err != nil {
			return res, err
		}
	}
	outcome := audit.Success
	det := map[string]any{"transport": d.Transport, "host": d.Host, "port": d.Port}
	if !res.OK {
		outcome = audit.Failure
		det["error"] = res.Message
	}
	err = s.audit.Record(ctx, audit.Event{
		Actor: actor, Action: "syslog_destination.test", TargetType: "syslog_destination", TargetID: d.Address(),
		OrganizationID: o.orgPtr(), Outcome: outcome, Details: det,
	})
	return res, err
}

func (s *Service) sendTest(ctx context.Context, d Destination, facility int, actor audit.Actor) TestResult {
	ctx, cancel := context.WithTimeout(ctx, dialTimeout+writeTimeout)
	defer cancel()
	c, err := dial(ctx, d)
	if err != nil {
		return TestResult{Message: describe(d, err)}
	}
	defer c.close()
	now := time.Now().UTC()
	body, _ := json.Marshal(map[string]any{
		"test": true, "message": "EasyRMM syslog destination test", "requestedBy": actor.Label, "at": now.Format(time.RFC3339Nano),
	})
	if err := c.send([][]byte{newFormatter(facility, s.hostname, s.version).format(now, 6, "test", body)}); err != nil {
		return TestResult{Message: describe(d, err)}
	}
	if c.refused(500 * time.Millisecond) {
		return TestResult{Message: describe(d, syscall.ECONNREFUSED)}
	}
	switch d.Transport {
	case UDP:
		return TestResult{OK: true, Message: "Sent. UDP does not confirm delivery: check that the collector received it."}
	case RELP:
		return TestResult{OK: true, Message: "Connected over RELP and the collector acknowledged the message."}
	case RELPS:
		return TestResult{OK: true, Message: "Connected over RELP with TLS, the collector's certificate checked out, and it acknowledged the message."}
	case TLS:
		return TestResult{OK: true, Message: "Connected over TLS, the collector's certificate checked out, and the message was sent."}
	}
	return TestResult{OK: true, Message: "Connected and sent the message."}
}

// Run forwards the audit log and device logs until ctx ends.
func (s *Service) Run(ctx context.Context) {
	defer s.closeConns()
	backoff := time.Duration(0)
	for {
		n, err := s.Forward(ctx)
		if _, lerr := s.ForwardLogs(ctx); lerr != nil && err == nil {
			err = lerr
		}
		wait := PollInterval
		switch {
		case ctx.Err() != nil:
			return
		case err != nil:
			backoff = min(max(2*backoff, time.Second), maxBackoff)
			wait = backoff
		case n >= BatchSize:
			backoff, wait = 0, 0
		default:
			backoff = 0
		}
		t := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			t.Stop()
			return
		case <-t.C:
		}
	}
}

// Forward sends one batch of audit records to each destination carrying the
// audit log and returns how many it sent to the busiest. Only one server
// forwards at a time; the others find nothing to do.
func (s *Service) Forward(ctx context.Context) (int, error) {
	// Held while the audit log is restricted: the database may be a restore
	// that must not send to the production collector (ADR-0062).
	if s.audit.Restricted() != "" {
		return 0, nil
	}
	most := 0
	var failed error
	ids, err := s.auditDestinations(ctx)
	if err != nil {
		return 0, err
	}
	for _, id := range ids {
		n, ferr := s.forwardAudit(ctx, id)
		most = max(most, n)
		if ferr != nil && failed == nil {
			failed = ferr
		}
	}
	s.pruneConns(ctx)
	return most, failed
}

func (s *Service) auditDestinations(ctx context.Context) ([]uuid.UUID, error) {
	var ids []uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id FROM syslog_destinations WHERE carries_audit AND (enabled OR last_id < drain_until) ORDER BY created_at, id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			ids = append(ids, id)
		}
		return rows.Err()
	})
	return ids, err
}

func (s *Service) forwardAudit(ctx context.Context, id uuid.UUID) (int, error) {
	var sent int
	var failed error
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var locked bool
		if err := tx.QueryRow(ctx, `SELECT pg_try_advisory_xact_lock($1)`, int64(lockForward)).Scan(&locked); err != nil {
			return err
		}
		if !locked {
			return nil
		}
		r, err := loadRow(ctx, tx, id, false)
		if err != nil {
			return err
		}
		if r == nil || !r.carriesAudit || !r.enabled && !r.stopping() {
			s.dropConn(id)
			return nil
		}
		batch, err := readAfter(ctx, tx, r.lastID, BatchSize)
		if err != nil {
			return err
		}
		if !r.enabled {
			for len(batch) > 0 && batch[len(batch)-1].ID > r.drainUntil {
				batch = batch[:len(batch)-1]
			}
		}
		if len(batch) == 0 {
			return nil
		}
		d, err := s.destinationOf(r)
		var cn *conn
		if err == nil {
			cn, err = s.connect(ctx, id, d, r.updatedAt.String())
		}
		if err == nil {
			f := newFormatter(r.facility, s.hostname, s.version)
			msgs := make([][]byte, 0, len(batch))
			for _, rec := range batch {
				m, ferr := f.message(rec, cn.limit)
				if ferr != nil {
					return ferr
				}
				msgs = append(msgs, m)
			}
			if err = cn.send(msgs); err != nil {
				s.dropConn(id)
			}
		}
		if err != nil {
			failed = err
			return s.recordFailure(ctx, tx, r, d, err, "audit")
		}
		sent = len(batch)
		if err = recordDelivery(ctx, tx, id, "audit", true, sent, ""); err != nil {
			return err
		}
		if _, err = tx.Exec(ctx, `UPDATE syslog_destinations SET last_id = $2, last_sent_at = now() WHERE id = $1`, id, batch[len(batch)-1].ID); err != nil {
			return err
		}
		return s.recordSuccess(ctx, tx, r, d)
	})
	if err != nil {
		return 0, err
	}
	return sent, failed
}

// connect reuses the destination's open connection while its settings are
// unchanged and the collector has not closed it.
func (s *Service) connect(ctx context.Context, id uuid.UUID, d Destination, key string) (*conn, error) {
	s.mu.Lock()
	dc := s.conns[id]
	s.mu.Unlock()
	if dc != nil && dc.key == key && dc.c.alive() {
		return dc.c, nil
	}
	s.dropConn(id)
	dctx, cancel := context.WithTimeout(ctx, dialTimeout)
	defer cancel()
	c, err := dial(dctx, d)
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	s.conns[id] = &destConn{c: c, key: key}
	s.mu.Unlock()
	return c, nil
}

func (s *Service) dropConn(id uuid.UUID) {
	s.mu.Lock()
	dc := s.conns[id]
	delete(s.conns, id)
	s.mu.Unlock()
	if dc != nil {
		dc.c.close()
	}
}

func (s *Service) closeConns() {
	s.mu.Lock()
	all := s.conns
	s.conns = map[uuid.UUID]*destConn{}
	s.mu.Unlock()
	for _, dc := range all {
		dc.c.close()
	}
}

// pruneConns closes the connections of destinations that are turned off or
// gone.
func (s *Service) pruneConns(ctx context.Context) {
	var on []uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id FROM syslog_destinations WHERE enabled OR last_id < drain_until`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			on = append(on, id)
		}
		return rows.Err()
	})
	if err != nil {
		return
	}
	s.mu.Lock()
	var drop []uuid.UUID
	for id := range s.conns {
		if !slices.Contains(on, id) {
			drop = append(drop, id)
		}
	}
	s.mu.Unlock()
	for _, id := range drop {
		s.dropConn(id)
	}
}

func readAfter(ctx context.Context, tx pgx.Tx, after int64, limit int) ([]stored, error) {
	rows, err := tx.Query(ctx, `
		SELECT id, occurred_at, actor_type, actor_id, actor_label, organization_id, site_id, device_id,
		       action, target_type, target_id, outcome, source_ip, user_agent, details, prev_hash, entry_hash
		FROM audit_log WHERE id > $1 ORDER BY id LIMIT $2`, after, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []stored
	for rows.Next() {
		var e stored
		var actorType, outcome string
		var details []byte
		if err := rows.Scan(&e.ID, &e.OccurredAt, &actorType, &e.ActorID, &e.ActorLabel, &e.OrganizationID, &e.SiteID,
			&e.DeviceID, &e.Action, &e.TargetType, &e.TargetID, &outcome, &e.SourceIP, &e.UserAgent, &details,
			&e.prevHash, &e.entryHash); err != nil {
			return nil, err
		}
		e.ActorType, e.Outcome = audit.ActorType(actorType), audit.Outcome(outcome)
		if err := json.Unmarshal(details, &e.Details); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

// destinationOf is a stored destination as it is dialed: an organization's
// under ADR-0053's organization policy, with the addresses a super
// administrator approved.
func (s *Service) destinationOf(r *row) (Destination, error) {
	d, err := r.destination(s.sealer)
	if r.org != nil {
		var covered []string
		if r.privateApproved {
			covered = r.approvedPrefixes
		}
		d.Strict = s.strict(true, covered)
	}
	return d, err
}
