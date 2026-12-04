// Package bmc keeps a site's list of management controllers (BMCs) and what
// the site's BMC reader read from them over Redfish (ADR-0098): the list and
// its account credentials, the nomination of the reader, the certificate pin,
// and the reader's two requests (its targets, and its readings).
package bmc

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/hardware"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Audit actions. None carries a secret.
const (
	ActionCreate    = "bmc.create"
	ActionUpdate    = "bmc.update"
	ActionDelete    = "bmc.delete"
	ActionPinReset  = "bmc.pin_reset"
	ActionReader    = "site.bmc_reader"
	maxName         = 200
	maxEvents       = 50
	maxStoredDetail = 500
)

// Credentials is what the service needs of the keystore's credentials.
type Credentials interface {
	CreateCredential(ctx context.Context, c access.Caller, kind string, id uuid.UUID, in keystore.CredentialInput) (*keystore.Credential, error)
	UpdateCredential(ctx context.Context, c access.Caller, id uuid.UUID, p keystore.CredentialPatch) (*keystore.Credential, error)
	GetCredential(ctx context.Context, c access.Caller, id uuid.UUID) (*keystore.Credential, error)
	DeleteCredential(ctx context.Context, c access.Caller, id uuid.UUID) error
	ReadForReader(ctx context.Context, c access.Caller, credential, reader uuid.UUID) (*keystore.BMCAccount, error)
}

// Hardware is what the service needs of the hardware service: to store the
// reading under the linked device, and to ask the reader for a reading now.
type Hardware interface {
	RecordRedfish(ctx context.Context, deviceID uuid.UUID, rep *agentproto.RedfishReport) (int, error)
	ReadNow(ctx context.Context, c access.Caller, deviceID uuid.UUID) error
}

// StepUp is httpapi.Sessions' VerifyStepUp (ADR-0055).
type StepUp interface {
	VerifyStepUp(ctx context.Context) error
}

// Service is the BMC list and the reader's side of it.
type Service struct {
	db     *database.DB
	audit  *audit.Logger
	creds  Credentials
	hw     Hardware
	stepUp StepUp
	log    *slog.Logger
}

// New builds the service.
func New(db *database.DB, auditLog *audit.Logger, creds Credentials, hw *hardware.Service, stepUp StepUp, log *slog.Logger) *Service {
	return &Service{db: db, audit: auditLog, creds: creds, hw: hw, stepUp: stepUp, log: log}
}

// Item is one judged thing of a reading (a temperature, a fan, a power
// supply), as the console shows it.
type Item struct {
	Kind   string         `json:"kind"`
	Label  string         `json:"label"`
	State  string         `json:"state"`
	Reason string         `json:"reason,omitempty"`
	Detail string         `json:"detail,omitempty"`
	Facts  map[string]any `json:"facts,omitempty"`
}

// Event is one entry of the controller's System Event Log.
type Event struct {
	Severity string    `json:"severity"`
	Created  time.Time `json:"created"`
	Code     string    `json:"code,omitempty"`
	Message  string    `json:"message"`
}

// BMC is one controller with its last reading. The account's secret and user
// name are never in it.
type BMC struct {
	ID           uuid.UUID `json:"id"`
	SiteID       uuid.UUID `json:"siteId"`
	Name         string    `json:"name"`
	Address      string    `json:"address"`
	CredentialID uuid.UUID `json:"credentialId"`
	DeviceID     uuid.UUID `json:"deviceId"`
	DeviceName   string    `json:"deviceName"`
	// Agentless is true when the computer is the record made for the controller
	// (it has no EasyRMM agent).
	Agentless bool `json:"agentless"`
	// Pin is the pinned certificate's SHA-256, empty before the first reading;
	// Seen is the last one the controller presented. PinChanged is true when
	// the controller now presents another one, which stops the reading.
	Pin        string     `json:"pin"`
	Seen       string     `json:"seen"`
	PinChanged bool       `json:"pinChanged"`
	ReadAt     *time.Time `json:"readAt"`
	// State is the last reading's: read, or why not (Reason, Detail).
	State      string  `json:"state"`
	Reason     string  `json:"reason"`
	Detail     string  `json:"detail"`
	Model      string  `json:"model"`
	PowerState string  `json:"powerState"`
	Health     string  `json:"health"`
	Items      []Item  `json:"items"`
	Events     []Event `json:"events"`
	Route      string  `json:"route"`
}

// SiteView is a site's BMC list with its reader.
type SiteView struct {
	ReaderDeviceID *uuid.UUID `json:"readerDeviceId"`
	ReaderName     string     `json:"readerName"`
	CanManage      bool       `json:"canManage"`
	Items          []BMC      `json:"items"`
}

// Input is a new controller. DeviceID names the computer it belongs to; without
// one, a server record without an agent is made in the site, named after the
// controller's host name. Either CredentialID names an account of kind
// controller that exists, or Username and Password make a new one.
type Input struct {
	Name         string     `json:"name"`
	Address      string     `json:"address"`
	DeviceID     *uuid.UUID `json:"deviceId"`
	CredentialID *uuid.UUID `json:"credentialId"`
	Username     string     `json:"username"`
	Password     string     `json:"password"`
}

// Patch changes what it names. A username or password changes the account the
// controller uses.
type Patch struct {
	Name         *string    `json:"name"`
	Address      *string    `json:"address"`
	DeviceID     *uuid.UUID `json:"deviceId"`
	CredentialID *uuid.UUID `json:"credentialId"`
	Username     *string    `json:"username"`
	Password     *string    `json:"password"`
}

const route = "redfish"

var hexPin = regexp.MustCompile(`^[0-9a-f]{64}$`)

// CleanAddress checks a controller's address: a host name or an IP address,
// with an optional port, and nothing else (no scheme, path or user).
func CleanAddress(s string) (string, error) {
	s = strings.TrimSpace(s)
	bad := apperr.Invalid("address", "Enter the controller's host name or IP address, with a port if it is not 443. No https:// and no path.")
	if s == "" || len(s) > 300 || strings.ContainsAny(s, "/\\?#@ \t\r\n") {
		return "", bad
	}
	host, port := s, ""
	switch h, p, err := net.SplitHostPort(s); {
	case err == nil:
		host, port = h, p
	case strings.HasPrefix(s, "[") && strings.HasSuffix(s, "]"):
		host = s[1 : len(s)-1]
	case strings.Contains(s, ":"):
		// A bare IPv6 address is accepted and written with brackets.
		a, perr := netip.ParseAddr(s)
		if perr != nil || !a.Is6() {
			return "", bad
		}
		return "[" + a.String() + "]", nil
	}
	if port != "" {
		if n, err := strconv.Atoi(port); err != nil || n < 1 || n > 65535 {
			return "", bad
		}
	}
	if a, err := netip.ParseAddr(host); err == nil {
		if a.Is6() {
			host = "[" + a.String() + "]"
		} else {
			host = a.String()
		}
	} else if !validHost(host) {
		return "", bad
	}
	if port != "" {
		return host + ":" + port, nil
	}
	return host, nil
}

var hostPart = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9_-]{0,61}[A-Za-z0-9])?$`)

func validHost(h string) bool {
	h = strings.TrimSuffix(h, ".")
	if h == "" || len(h) > 253 {
		return false
	}
	for _, p := range strings.Split(h, ".") {
		if !hostPart.MatchString(p) {
			return false
		}
	}
	return true
}

func cleanName(s string) (string, error) {
	s = strings.Join(strings.Fields(s), " ")
	if s == "" || utf8.RuneCountInString(s) > maxName {
		return "", apperr.Invalid("name", "Enter a name of at most 200 characters.")
	}
	return s, nil
}

func trunc(s string, n int) string {
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n]
}

type site struct {
	org      uuid.UUID
	id       uuid.UUID
	reader   *uuid.UUID
	readerNm string
}

func (s *Service) site(ctx context.Context, c access.Caller, id uuid.UUID) (*site, error) {
	x := site{id: id}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT s.organization_id, s.bmc_reader_device_id, coalesce(d.name, '')
			FROM sites s LEFT JOIN devices d ON d.id = s.bmc_reader_device_id AND d.site_id = s.id WHERE s.id = $1`, id).Scan(&x.org, &x.reader, &x.readerNm)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	return &x, nil
}

// manage checks the right to change a site's controllers and, as every change
// touches an account, a recent step-up.
func (s *Service) manage(ctx context.Context, c access.Caller, st *site) error {
	if c.IsSystem() || c.Principal == nil {
		return apperr.Forbidden()
	}
	if err := c.Require(rbac.PermSiteManage, rbac.Site(st.org, st.id)); err != nil {
		return err
	}
	if s.stepUp == nil {
		return apperr.Forbidden()
	}
	return s.stepUp.VerifyStepUp(ctx)
}

const columns = `b.id, b.site_id, b.name, b.address, b.credential_id, b.device_id, d.name, d.agent_public_key IS NULL, b.pin_sha256, b.seen_sha256,
	b.last_read_at, b.last_state, b.last_reason, b.last_detail, b.last_model, b.last_power, b.last_health, b.last_items, b.last_events`

const from = ` FROM bmcs b JOIN devices d ON d.id = b.device_id `

func scan(row pgx.Row) (BMC, error) {
	var x BMC
	var items, events []byte
	err := row.Scan(&x.ID, &x.SiteID, &x.Name, &x.Address, &x.CredentialID, &x.DeviceID, &x.DeviceName, &x.Agentless, &x.Pin, &x.Seen,
		&x.ReadAt, &x.State, &x.Reason, &x.Detail, &x.Model, &x.PowerState, &x.Health, &items, &events)
	if err != nil {
		return x, err
	}
	x.Items, x.Events, x.Route = []Item{}, []Event{}, route
	if json.Unmarshal(items, &x.Items) != nil || x.Items == nil {
		x.Items = []Item{}
	}
	if json.Unmarshal(events, &x.Events) != nil || x.Events == nil {
		x.Events = []Event{}
	}
	x.PinChanged = x.Pin != "" && x.Seen != "" && x.Pin != x.Seen
	return x, nil
}

func (s *Service) list(ctx context.Context, scope database.Scope, where string, args ...any) ([]BMC, error) {
	out := []BMC{}
	err := s.db.ReadTx(ctx, scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+columns+from+where+` ORDER BY lower(b.name), b.id`, args...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			x, err := scan(rows)
			if err != nil {
				return err
			}
			out = append(out, x)
		}
		return rows.Err()
	})
	return out, err
}

// Site lists a site's controllers and says which computer reads them.
func (s *Service) Site(ctx context.Context, c access.Caller, siteID uuid.UUID) (*SiteView, error) {
	st, err := s.site(ctx, c, siteID)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermSiteView, rbac.Site(st.org, st.id)); err != nil {
		return nil, err
	}
	items, err := s.list(ctx, c.Scope, `WHERE b.site_id = $1`, siteID)
	if err != nil {
		return nil, err
	}
	return &SiteView{ReaderDeviceID: st.reader, ReaderName: st.readerNm, CanManage: c.Can(rbac.PermSiteManage, rbac.Site(st.org, st.id)), Items: items}, nil
}

// ForDevice gives the controller linked to a device, if any, to whoever may
// view the device.
func (s *Service) ForDevice(ctx context.Context, c access.Caller, deviceID uuid.UUID) ([]BMC, error) {
	if _, err := devices.Lookup(ctx, s.db, c, deviceID); err != nil {
		return nil, err
	}
	return s.list(ctx, database.System, `WHERE b.device_id = $1`, deviceID)
}

func (s *Service) get(ctx context.Context, c access.Caller, id uuid.UUID) (*BMC, *site, error) {
	xs, err := s.list(ctx, c.Scope, `WHERE b.id = $1`, id)
	if err != nil {
		return nil, nil, err
	}
	if len(xs) == 0 {
		return nil, nil, apperr.NotFound()
	}
	st, err := s.site(ctx, c, xs[0].SiteID)
	if err != nil {
		return nil, nil, err
	}
	if err := c.Require(rbac.PermSiteView, rbac.Site(st.org, st.id)); err != nil {
		return nil, nil, err
	}
	return &xs[0], st, nil
}

func (s *Service) event(c access.Caller, action string, st *site, x *BMC, d map[string]any) audit.Event {
	e := audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: st.org, SiteID: st.id,
		TargetType: "bmc", TargetID: x.ID.String(), Details: d}
	e.DeviceID = x.DeviceID
	return e
}

// SetReader nominates the computer whose agent reads the site's controllers,
// or with nil takes the nomination back.
func (s *Service) SetReader(ctx context.Context, c access.Caller, siteID uuid.UUID, device *uuid.UUID) error {
	st, err := s.site(ctx, c, siteID)
	if err != nil {
		return err
	}
	if err := s.manage(ctx, c, st); err != nil {
		return err
	}
	if device != nil {
		d, err := devices.Lookup(ctx, s.db, c, *device)
		if err != nil {
			return apperr.Invalid("deviceId", "Choose a computer of this site.")
		}
		if d.SiteID != siteID {
			return apperr.Invalid("deviceId", "Choose a computer of this site.")
		}
		if d.Agent == nil {
			return apperr.Invalid("deviceId", "This computer has no EasyRMM agent to read with.")
		}
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE sites SET bmc_reader_device_id = $2 WHERE id = $1`, siteID, device); err != nil {
			return err
		}
		d := map[string]any{"cleared": device == nil}
		e := audit.Event{Actor: c.Actor, Action: ActionReader, Outcome: audit.Success, OrganizationID: st.org, SiteID: siteID,
			TargetType: "site", TargetID: siteID.String(), Details: d}
		if device != nil {
			e.DeviceID = *device
		}
		return s.audit.Write(ctx, tx, e)
	})
}

// linkable checks that a device may hold a controller's reading: it is in the
// site and no other controller is linked to it.
func (s *Service) linkable(ctx context.Context, c access.Caller, siteID, deviceID uuid.UUID, self uuid.UUID) error {
	d, err := devices.Lookup(ctx, s.db, c, deviceID)
	if err != nil || d.SiteID != siteID {
		return apperr.Invalid("deviceId", "Choose a computer of this site.")
	}
	var other uuid.UUID
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT id FROM bmcs WHERE device_id = $1 AND id <> $2`, deviceID, self).Scan(&other)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return err
	}
	if other != uuid.Nil {
		return apperr.Conflict("device_has_controller", "Another controller is already linked to this computer.")
	}
	return nil
}

// account finds or makes the account a controller reads with. made says that
// the credential is new, so that a failed save can take it back.
func (s *Service) account(ctx context.Context, c access.Caller, st *site, name string, id *uuid.UUID, user, password string) (cred uuid.UUID, made bool, err error) {
	if id != nil {
		x, err := s.creds.GetCredential(ctx, c, *id)
		if err != nil {
			return uuid.Nil, false, apperr.Invalid("credentialId", "Choose an account of kind controller.")
		}
		if x.Kind != keystore.KindBMC || x.OrganizationID != st.org || (x.SiteID != nil && *x.SiteID != st.id) {
			return uuid.Nil, false, apperr.Invalid("credentialId", "Choose an account of kind controller, kept for this site or its organization.")
		}
		return x.ID, false, nil
	}
	user = strings.TrimSpace(user)
	if user == "" || password == "" {
		return uuid.Nil, false, apperr.Invalid("username", "Enter the account's user name and password, or choose a stored account.")
	}
	x, err := s.creds.CreateCredential(ctx, c, "site", st.id, keystore.CredentialInput{
		Name: trunc(name+" (controller account)", keystore.MaxCredentialName), Kind: keystore.KindBMC, Username: user, Secret: password,
		Notes: "Read-only account of a management controller. Used by the site's BMC reader."})
	if err != nil {
		return uuid.Nil, false, err
	}
	return x.ID, true, nil
}

// Create adds a controller to a site.
func (s *Service) Create(ctx context.Context, c access.Caller, siteID uuid.UUID, in Input) (*BMC, error) {
	st, err := s.site(ctx, c, siteID)
	if err != nil {
		return nil, err
	}
	if err := s.manage(ctx, c, st); err != nil {
		return nil, err
	}
	name, err := cleanName(in.Name)
	if err != nil {
		return nil, err
	}
	addr, err := CleanAddress(in.Address)
	if err != nil {
		return nil, err
	}
	if in.DeviceID != nil {
		if err := s.linkable(ctx, c, siteID, *in.DeviceID, uuid.Nil); err != nil {
			return nil, err
		}
	}
	cred, made, err := s.account(ctx, c, st, name, in.CredentialID, in.Username, in.Password)
	if err != nil {
		return nil, err
	}
	x := &BMC{ID: uuid.New()}
	made2 := in.DeviceID == nil
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		device := in.DeviceID
		if device == nil {
			// An agentless server record in the site: alerts, notifications and
			// reports work on it as on any device.
			var id uuid.UUID
			host := hostOf(addr)
			if err := tx.QueryRow(ctx, `INSERT INTO devices (organization_id, site_id, name, hostname, platform, role)
				VALUES ($1, $2, $3, $3, 'other', 'server') RETURNING id`, st.org, siteID, host).Scan(&id); err != nil {
				return err
			}
			device = &id
		}
		x.DeviceID = *device
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM bmcs WHERE site_id = $1`, siteID).Scan(&n); err != nil {
			return err
		}
		if n >= agentproto.MaxBMCsPerSite {
			return apperr.Conflict("too_many_controllers", fmt.Sprintf("A site lists at most %d controllers.", agentproto.MaxBMCsPerSite))
		}
		if _, err := tx.Exec(ctx, `INSERT INTO bmcs (id, organization_id, site_id, name, address, credential_id, device_id, created_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`, x.ID, st.org, siteID, name, addr, cred, *device, c.Actor.Label); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.event(c, ActionCreate, st, x, map[string]any{"newRecord": made2, "newAccount": made}))
	})
	if err != nil {
		if made {
			if derr := s.creds.DeleteCredential(context.WithoutCancel(ctx), c, cred); derr != nil {
				s.log.Warn("bmc: taking back a controller account after a failed save", "error", derr)
			}
		}
		return nil, mapUnique(err)
	}
	return s.byID(ctx, c, x.ID)
}

// hostOf is the host part of a controller's address, for the name of its
// server record.
func hostOf(addr string) string {
	if h, _, err := net.SplitHostPort(addr); err == nil {
		addr = h
	}
	return strings.Trim(addr, "[]")
}

func mapUnique(err error) error {
	var pe interface{ SQLState() string }
	if errors.As(err, &pe) && pe.SQLState() == "23505" {
		return apperr.Conflict("name_taken", "A controller of this site already has that name.")
	}
	return err
}

func (s *Service) byID(ctx context.Context, c access.Caller, id uuid.UUID) (*BMC, error) {
	x, _, err := s.get(ctx, c, id)
	return x, err
}

// Update changes a controller.
func (s *Service) Update(ctx context.Context, c access.Caller, id uuid.UUID, p Patch) (*BMC, error) {
	cur, st, err := s.get(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if err := s.manage(ctx, c, st); err != nil {
		return nil, err
	}
	name, addr, device, cred := cur.Name, cur.Address, cur.DeviceID, cur.CredentialID
	if p.Name != nil {
		if name, err = cleanName(*p.Name); err != nil {
			return nil, err
		}
	}
	if p.Address != nil {
		if addr, err = CleanAddress(*p.Address); err != nil {
			return nil, err
		}
	}
	if p.DeviceID != nil && *p.DeviceID != cur.DeviceID {
		if err := s.linkable(ctx, c, st.id, *p.DeviceID, id); err != nil {
			return nil, err
		}
		device = *p.DeviceID
	}
	if p.CredentialID != nil {
		if cred, _, err = s.account(ctx, c, st, name, p.CredentialID, "", ""); err != nil {
			return nil, err
		}
	}
	if p.Username != nil || p.Password != nil {
		patch := keystore.CredentialPatch{}
		if p.Username != nil {
			u := strings.TrimSpace(*p.Username)
			if u == "" {
				return nil, apperr.Invalid("username", "Enter the account's user name.")
			}
			patch.Username = &u
		}
		if p.Password != nil && *p.Password != "" {
			patch.Secret = p.Password
		}
		if _, err := s.creds.UpdateCredential(ctx, c, cred, patch); err != nil {
			return nil, err
		}
	}
	moved := addr != cur.Address
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		// Another address is another controller: its certificate is pinned anew.
		if _, err := tx.Exec(ctx, `UPDATE bmcs SET name = $2, address = $3, credential_id = $4, device_id = $5,
			pin_sha256 = CASE WHEN $6 THEN '' ELSE pin_sha256 END, seen_sha256 = CASE WHEN $6 THEN '' ELSE seen_sha256 END WHERE id = $1`,
			id, name, addr, cred, device, moved); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.event(c, ActionUpdate, st, cur, map[string]any{
			"renamed": name != cur.Name, "addressChanged": moved, "relinked": device != cur.DeviceID, "accountChanged": cred != cur.CredentialID,
			"credentialEdited": p.Username != nil || p.Password != nil}))
	})
	if err != nil {
		return nil, mapUnique(err)
	}
	return s.byID(ctx, c, id)
}

// Delete takes a controller off the list. Its account stays among the
// credentials.
func (s *Service) Delete(ctx context.Context, c access.Caller, id uuid.UUID) error {
	cur, st, err := s.get(ctx, c, id)
	if err != nil {
		return err
	}
	if err := s.manage(ctx, c, st); err != nil {
		return err
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM bmcs WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.event(c, ActionDelete, st, cur, nil))
	})
}

// ResetPin forgets the pinned certificate; the next reading pins the one the
// controller then presents.
func (s *Service) ResetPin(ctx context.Context, c access.Caller, id uuid.UUID) (*BMC, error) {
	cur, st, err := s.get(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if err := s.manage(ctx, c, st); err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE bmcs SET pin_sha256 = '', seen_sha256 = '' WHERE id = $1`, id); err != nil {
			return err
		}
		// The fingerprints are public facts about a certificate, not secrets.
		return s.audit.Write(ctx, tx, s.event(c, ActionPinReset, st, cur, map[string]any{"was": cur.Pin, "seen": cur.Seen}))
	})
	if err != nil {
		return nil, err
	}
	return s.byID(ctx, c, id)
}

// ReadNow asks the site's reader for a reading at once (the hardware reading's
// own request, one in five minutes).
func (s *Service) ReadNow(ctx context.Context, c access.Caller, id uuid.UUID) error {
	_, st, err := s.get(ctx, c, id)
	if err != nil {
		return err
	}
	if err := c.Require(rbac.PermSiteView, rbac.Site(st.org, st.id)); err != nil {
		return err
	}
	if st.reader == nil {
		return apperr.Conflict("no_reader", "Choose this site's BMC reader first.")
	}
	return s.hw.ReadNow(ctx, c, *st.reader)
}

// Targets answers a reader: the controllers of its site, each with the
// account opened for this reading. A device that is not a site's reader, or
// has left the site, gets none.
func (s *Service) Targets(ctx context.Context, reader uuid.UUID) (agentproto.BMCTargets, error) {
	out := agentproto.BMCTargets{Targets: []agentproto.BMCTarget{}}
	type row struct {
		id, cred  uuid.UUID
		addr, pin string
	}
	var rows []row
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := tx.Query(ctx, `SELECT b.id, b.credential_id, b.address, b.pin_sha256 FROM bmcs b
			JOIN sites s ON s.id = b.site_id JOIN devices d ON d.id = s.bmc_reader_device_id AND d.site_id = s.id
			WHERE s.bmc_reader_device_id = $1 ORDER BY b.created_at, b.id LIMIT $2`, reader, agentproto.MaxBMCsPerSite)
		if err != nil {
			return err
		}
		defer r.Close()
		for r.Next() {
			var x row
			if err := r.Scan(&x.id, &x.cred, &x.addr, &x.pin); err != nil {
				return err
			}
			rows = append(rows, x)
		}
		return r.Err()
	})
	if err != nil {
		return out, err
	}
	sys := access.System("bmc reader")
	for _, x := range rows {
		a, err := s.creds.ReadForReader(ctx, sys, x.cred, reader)
		if err != nil {
			// The reading cannot be made; say so on the controller, not an old healthy.
			s.log.Warn("bmc: opening a controller account failed", "bmc", x.id, "error", err)
			rep := &agentproto.RedfishReport{Section: agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonAccessDenied,
				Detail: "The controller's account could not be opened from the keystore."}}
			if _, rerr := s.record(ctx, reader, x.id, rep); rerr != nil {
				s.log.Warn("bmc: noting an unopened account failed", "bmc", x.id, "error", rerr)
			}
			continue
		}
		out.Targets = append(out.Targets, agentproto.BMCTarget{ID: x.id.String(), Address: x.addr, Username: a.Username, Password: string(a.Secret), Pin: x.pin})
		a.Wipe()
	}
	return out, nil
}

// Record stores a reader's readings. A reading of a controller that is not on
// the reader's site list is dropped.
func (s *Service) Record(ctx context.Context, reader uuid.UUID, in agentproto.BMCReadings) error {
	for i, r := range in.Readings {
		if i == agentproto.MaxBMCsPerSite {
			break
		}
		id, err := uuid.Parse(r.ID)
		if err != nil {
			continue
		}
		rep := r.Report
		if _, err := s.record(ctx, reader, id, &rep); err != nil {
			return err
		}
	}
	return nil
}

// record stores one reading of one controller of the reader's site, then
// gives it to the linked device. It reports whether the controller was found.
func (s *Service) record(ctx context.Context, reader, id uuid.UUID, rep *agentproto.RedfishReport) (bool, error) {
	read := rep.State == agentproto.FactRead
	var items []Item
	var events []Event
	if read {
		judged, sev := hardware.JudgeRedfish(rep)
		for _, it := range judged {
			items = append(items, Item{Kind: it.Kind, Label: it.Label, State: it.State, Reason: it.Reason, Detail: it.Detail, Facts: it.Facts})
		}
		for i, e := range rep.Events {
			if e.ID == "" || e.Created.IsZero() {
				continue
			}
			events = append(events, Event{Severity: sev[i], Created: e.Created, Code: trunc(e.Code, 200), Message: trunc(e.Message, 500)})
		}
		slices.SortStableFunc(events, func(a, b Event) int { return b.Created.Compare(a.Created) })
		if len(events) > maxEvents {
			events = events[:maxEvents]
		}
	}
	if items == nil {
		items = []Item{}
	}
	if events == nil {
		events = []Event{}
	}
	itemsJSON, err := json.Marshal(items)
	if err != nil {
		return false, err
	}
	eventsJSON, err := json.Marshal(events)
	if err != nil {
		return false, err
	}
	fp := ""
	if hexPin.MatchString(rep.Fingerprint) {
		fp = rep.Fingerprint
	}
	var device *uuid.UUID
	found := true
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var pin string
		var linked uuid.UUID
		var sameSite bool
		err := tx.QueryRow(ctx, `SELECT b.pin_sha256, b.device_id, (SELECT d.site_id = b.site_id FROM devices d WHERE d.id = b.device_id)
			FROM bmcs b JOIN sites s ON s.id = b.site_id JOIN devices rd ON rd.id = s.bmc_reader_device_id AND rd.site_id = s.id
			WHERE b.id = $1 AND s.bmc_reader_device_id = $2 FOR UPDATE OF b`, id, reader).Scan(&pin, &linked, &sameSite)
		if errors.Is(err, pgx.ErrNoRows) {
			found = false
			return nil
		}
		if err != nil {
			return err
		}
		// The first certificate seen is pinned (ADR-0098, trust on first use).
		if pin == "" && read && fp != "" {
			pin = fp
		}
		seen := fp
		if _, err := tx.Exec(ctx, `UPDATE bmcs SET pin_sha256 = $2, seen_sha256 = CASE WHEN $3 = '' THEN seen_sha256 ELSE $3 END,
			last_read_at = now(), last_state = $4, last_reason = $5, last_detail = $6, last_model = $7, last_power = $8, last_health = $9,
			last_items = $10, last_events = $11 WHERE id = $1`,
			id, pin, seen, trunc(rep.State, 32), trunc(rep.Reason, 64), trunc(rep.Detail, maxStoredDetail),
			trunc(rep.Model, 200), trunc(rep.PowerState, 32), trunc(rep.Health, 32), itemsJSON, eventsJSON); err != nil {
			return err
		}
		// A computer that was moved to another site no longer holds the reading.
		if sameSite {
			device = &linked
		}
		return nil
	})
	if err != nil || !found {
		return found, err
	}
	if device != nil && read {
		if _, err := s.hw.RecordRedfish(ctx, *device, rep); err != nil {
			return true, err
		}
	}
	return true, nil
}
