// Package warranty asks the makers' warranty services when each asset's
// warranty ends, keeps what they said (ADR-0118), and keeps the operating
// system lifecycle value of every asset current. A lookup sends an asset's
// serial number to its maker, so it happens only once an operator has entered
// that maker's API credentials.
package warranty

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/assets"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/oslife"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// Pacing and caching of the lookups.
const (
	// refreshAfter is how long an answer is kept before it is asked again.
	refreshAfter = 30 * 24 * time.Hour
	// retryAfter is how long after a failed lookup the next one is made.
	retryAfter = 24 * time.Hour
	// pass is the most assets one maker is asked about in one pass.
	pass = 200
	// lock keeps two servers on one database from looking up at once.
	lock int64 = 0x4552_4d4d_5741_5252 // "ERMMWARR"
)

// Timing of the loop; variables so that a test can shorten them.
var (
	passEvery = 15 * time.Minute
	firstPass = 30 * time.Second
	// spacing is the wait between two requests to one service.
	spacing = 2 * time.Second
)

// Service keeps warranty lookups.
type Service struct {
	db     *database.DB
	audit  *audit.Logger
	sealer *secrets.Sealer
	assets *assets.Service
	log    *slog.Logger
	env    func() addrpolicy.Env

	// The services' addresses, the host check and the HTTP client, which
	// tests replace.
	dellTokenURL, dellURL, lenovoURL string
	host                             func(string) bool
	client                           func() (*http.Client, error)
	now                              func() time.Time
}

// New builds the service.
func New(db *database.DB, auditLog *audit.Logger, sealer *secrets.Sealer, assetSvc *assets.Service, env func() addrpolicy.Env, log *slog.Logger) *Service {
	s := &Service{
		db: db, audit: auditLog, sealer: sealer, assets: assetSvc, env: env, log: log, now: time.Now,
		dellTokenURL: dellTokenURL, dellURL: dellWarrantyURL, lenovoURL: lenovoURL,
	}
	s.client = func() (*http.Client, error) {
		e := addrpolicy.Env{}
		if s.env != nil {
			e = s.env()
		}
		c, _, err := addrpolicy.NewClient(addrpolicy.Policy{Mode: addrpolicy.Organization, Env: e}, nil)
		if err != nil {
			return nil, err
		}
		c.Timeout = time.Minute
		// A redirect would carry the credentials elsewhere.
		c.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
		return c, nil
	}
	return s
}

// Vendor is one maker's credentials as the console shows them: never the
// secret.
type Vendor struct {
	Vendor     string     `json:"vendor"`
	Configured bool       `json:"configured"`
	ClientID   string     `json:"clientId,omitempty"`
	LastAt     *time.Time `json:"lastAt,omitempty"`
	LastError  string     `json:"lastError,omitempty"`
}

// Settings is the warranty settings page.
type Settings struct {
	Vendors []Vendor `json:"vendors"`
	// TableDate is the day of the operating system lifecycle table.
	TableDate string `json:"tableDate"`
}

func aad(vendor string) []byte { return []byte("warranty-vendor:" + vendor) }

func mayConfigure(c access.Caller) error { return c.Require(rbac.PermSettingsManage, rbac.Resource{}) }

// GetSettings reads the settings.
func (s *Service) GetSettings(ctx context.Context, c access.Caller) (*Settings, error) {
	if err := mayConfigure(c); err != nil {
		return nil, err
	}
	out := &Settings{TableDate: oslife.TableDate()}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		for _, v := range []string{VendorDell, VendorLenovo} {
			one := Vendor{Vendor: v, Configured: true}
			err := tx.QueryRow(ctx, `SELECT client_id, last_at, last_error FROM warranty_vendor_settings WHERE vendor = $1`, v).
				Scan(&one.ClientID, &one.LastAt, &one.LastError)
			if errors.Is(err, pgx.ErrNoRows) {
				one = Vendor{Vendor: v}
			} else if err != nil {
				return err
			}
			out.Vendors = append(out.Vendors, one)
		}
		return nil
	})
	return out, err
}

// VendorInput is what an operator enters. Dell takes an API key (client ID)
// and secret; Lenovo takes a ClientID, sent as Secret.
type VendorInput struct {
	ClientID string `json:"clientId"`
	Secret   string `json:"secret"`
}

// SetVendor stores a maker's credentials and makes its assets due.
func (s *Service) SetVendor(ctx context.Context, c access.Caller, vendor string, in VendorInput) error {
	if err := mayConfigure(c); err != nil {
		return err
	}
	if vendor != VendorDell && vendor != VendorLenovo {
		return apperr.NotFound()
	}
	in.ClientID, in.Secret = strings.TrimSpace(in.ClientID), strings.TrimSpace(in.Secret)
	f := apperr.Fields{}
	f.Check(vendor != VendorDell || (in.ClientID != "" && len(in.ClientID) <= 200), "clientId", "Enter the API key.")
	f.Check(in.Secret != "" && len(in.Secret) <= 500, "secret", "Enter the secret.")
	if err := f.Err(); err != nil {
		return err
	}
	if vendor == VendorLenovo {
		in.ClientID = ""
	}
	sealed, err := s.sealer.Seal([]byte(in.Secret), aad(vendor))
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO warranty_vendor_settings (vendor, client_id, sealed_secret) VALUES ($1, $2, $3)
			ON CONFLICT (vendor) DO UPDATE SET client_id = $2, sealed_secret = $3, last_at = NULL, last_error = '', updated_at = now()`,
			vendor, in.ClientID, sealed); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE warranty_lookups SET next_at = now() WHERE vendor = $1`, vendor); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, settingsEvent(c, "warranty.vendor_set", vendor))
	})
}

// RemoveVendor forgets a maker's credentials. What it answered stays, and is
// no longer refreshed.
func (s *Service) RemoveVendor(ctx context.Context, c access.Caller, vendor string) error {
	if err := mayConfigure(c); err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `DELETE FROM warranty_vendor_settings WHERE vendor = $1`, vendor)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return apperr.NotFound()
		}
		return s.audit.Write(ctx, tx, settingsEvent(c, "warranty.vendor_remove", vendor))
	})
}

func settingsEvent(c access.Caller, action, vendor string) audit.Event {
	return audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, TargetType: "warranty_vendor", TargetID: vendor}
}

// Reseal moves the stored secrets to the primary key after a key rotation.
func (s *Service) Reseal(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		for _, v := range []string{VendorDell, VendorLenovo} {
			var sealed string
			err := tx.QueryRow(ctx, `SELECT sealed_secret FROM warranty_vendor_settings WHERE vendor = $1 FOR UPDATE`, v).Scan(&sealed)
			if errors.Is(err, pgx.ErrNoRows) || (err == nil && !s.sealer.NeedsReseal(sealed)) {
				continue
			}
			if err != nil {
				return err
			}
			plain, err := s.sealer.Open(sealed, aad(v))
			if err != nil {
				return err
			}
			next, err := s.sealer.Seal(plain, aad(v))
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `UPDATE warranty_vendor_settings SET sealed_secret = $2 WHERE vendor = $1`, v, next); err != nil {
				return err
			}
		}
		return nil
	})
}

// credentialsOf reads a maker's credentials, ok false when none are stored.
func (s *Service) credentialsOf(ctx context.Context, vendor string) (c credentials, ok bool, err error) {
	var sealed string
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT client_id, sealed_secret FROM warranty_vendor_settings WHERE vendor = $1`, vendor).Scan(&c.clientID, &sealed)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return c, false, nil
	}
	if err != nil {
		return c, false, err
	}
	plain, err := s.sealer.Open(sealed, aad(vendor))
	if err != nil {
		return c, false, err
	}
	c.secret = string(plain)
	return c, true, nil
}

// asset is one asset a lookup is for.
type target struct {
	id, org     uuid.UUID
	serial, key string
	vendor      string
	shipped     string
}

const targetColumns = `a.id, a.organization_id, a.serial_number, a.serial_key, a.maker_key, coalesce(i.data->'warranty'->>'shipDate', '')`

const targetFrom = ` FROM assets a
	LEFT JOIN device_inventory i ON i.device_id = a.device_id
	LEFT JOIN warranty_lookups w ON w.asset_id = a.id`

func scanTarget(r pgx.CollectableRow) (target, error) {
	var t target
	var maker string
	err := r.Scan(&t.id, &t.org, &t.serial, &t.key, &maker, &t.shipped)
	t.vendor = vendorOf(maker)
	return t, err
}

// due lists the assets of a maker whose lookup is owed: never made, past its
// time, or made for another serial number.
func (s *Service) due(ctx context.Context, vendor string) ([]target, error) {
	makers := map[string][]string{VendorDell: {"dell", "alienware"}, VendorLenovo: {"lenovo"}, VendorHP: {"hp", "hpe"}}[vendor]
	var out []target
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+targetColumns+targetFrom+`
			WHERE a.maker_key = ANY ($1) AND a.serial_key <> '' AND a.kind <> 'virtual_machine' AND a.status NOT IN ('retired', 'disposed')
			  AND (w.asset_id IS NULL OR w.next_at <= $2 OR w.serial_key <> a.serial_key)
			ORDER BY w.next_at NULLS FIRST, a.id LIMIT $3`, makers, s.now(), pass)
		if err != nil {
			return err
		}
		out, err = pgx.CollectRows(rows, scanTarget)
		return err
	})
	allowed := out[:0]
	for _, t := range out {
		if devscope.Allowed(t.org) {
			allowed = append(allowed, t)
		}
	}
	return allowed, err
}

// answer is what a lookup stores.
type answer struct {
	state, reason string
	e             Entitlement
	wait          time.Duration
}

func answered(e Entitlement) answer {
	if !e.Found {
		return answer{state: oslife.StateUnknown, reason: "The maker's service does not know this serial number.", e: e, wait: refreshAfter}
	}
	return answer{state: oslife.StateReported, reason: e.ServiceLevel, e: e, wait: refreshAfter}
}

func failed(err error) answer {
	return answer{state: "unavailable", reason: "The lookup failed: " + err.Error() + ".", wait: retryAfter}
}

func nullDate(t time.Time) *time.Time {
	if t.IsZero() {
		return nil
	}
	return &t
}

// store keeps a lookup's answer and, when the maker gave a date, writes it to
// the asset as the vendor source. A failed lookup keeps the dates and the
// value of the last good one.
func (s *Service) store(ctx context.Context, t target, a answer) error {
	now := s.now().UTC()
	next := now.Add(a.wait)
	// Ask again the day after cover ends: it may have been renewed.
	if a.state == oslife.StateReported && a.e.End.After(now) {
		if after := a.e.End.Add(24 * time.Hour); after.Before(next) {
			next = after
		}
	}
	shipped := a.e.Shipped
	if shipped.IsZero() {
		shipped = parseDate(t.shipped)
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO warranty_lookups AS w (asset_id, organization_id, vendor, serial_key, state, reason,
				start_date, end_date, ship_date, service_level, looked_up_at, next_at)
			SELECT id, organization_id, $2, $3, $4, left($5, 500), $6, $7, $8, left($9, 200), $10, $11 FROM assets WHERE id = $1
			ON CONFLICT (asset_id) DO UPDATE SET organization_id = EXCLUDED.organization_id, vendor = $2, state = $4, reason = left($5, 500),
				start_date = CASE WHEN $4 = 'unavailable' AND w.serial_key = $3 THEN w.start_date ELSE $6 END,
				end_date = CASE WHEN $4 = 'unavailable' AND w.serial_key = $3 THEN w.end_date ELSE $7 END,
				ship_date = coalesce($8, w.ship_date),
				service_level = CASE WHEN $4 = 'unavailable' AND w.serial_key = $3 THEN w.service_level ELSE left($9, 200) END,
				serial_key = $3, looked_up_at = $10, next_at = $11`,
			t.id, t.vendor, t.key, a.state, a.reason, nullDate(a.e.Start), nullDate(a.e.End), nullDate(shipped), a.e.ServiceLevel, now, next); err != nil {
			return err
		}
		if a.state == "unavailable" {
			return nil
		}
		expiry := assets.Fact{State: a.state, Reason: a.reason}
		status := assets.Fact{State: a.state, Reason: a.reason}
		if a.state == oslife.StateReported {
			expiry.Value = a.e.End.Format(time.DateOnly)
			status.Value = "active"
			if a.e.End.Before(now.Truncate(24 * time.Hour)) {
				status.Value = "expired"
			}
		}
		return assets.WriteSource(ctx, tx, t.id, t.org, assets.SourceVendor, map[string]assets.Fact{"warranty_expiry": expiry, "warranty_status": status})
	})
}

// lookUp asks one maker about some of its assets and stores the answers. It
// returns the error that ends the maker's pass: refused credentials, a rate
// limit or an unreachable service.
func (s *Service) lookUp(ctx context.Context, vendor string, c credentials, list []target) (int, error) {
	done := 0
	var token string
	step := 1
	if vendor == VendorDell {
		step = dellBatch
		t, err := s.dellToken(ctx, c)
		if err != nil {
			return 0, err
		}
		token = t
	}
	for start := 0; start < len(list); start += step {
		if start > 0 {
			select {
			case <-ctx.Done():
				return done, ctx.Err()
			case <-time.After(spacing):
			}
		}
		batch := list[start:min(start+step, len(list))]
		answers := make([]answer, len(batch))
		var stop error
		switch vendor {
		case VendorDell:
			tags := make([]string, len(batch))
			for i, t := range batch {
				tags[i] = t.key
			}
			m, err := s.dell(ctx, token, tags)
			for i, t := range batch {
				if err != nil {
					answers[i], stop = failed(err), err
				} else {
					answers[i] = answered(m[strings.ToUpper(t.key)])
				}
			}
		default:
			e, err := s.lenovo(ctx, c, batch[0].serial)
			if err != nil {
				answers[0], stop = failed(err), err
			} else {
				answers[0] = answered(e)
			}
		}
		// Refused credentials and a rate limit say nothing of the assets.
		if errors.Is(stop, errAuth) || errors.Is(stop, errBusy) {
			return done, stop
		}
		for i, t := range batch {
			if err := s.store(ctx, t, answers[i]); err != nil {
				return done, err
			}
			done++
		}
		if stop != nil {
			return done, stop
		}
	}
	return done, nil
}

// Pass makes the lookups that are due, for every maker with credentials, and
// records HP computers as unsupported.
func (s *Service) Pass(ctx context.Context) error {
	hp, err := s.due(ctx, VendorHP)
	if err != nil {
		return err
	}
	for _, t := range hp {
		if err := s.store(ctx, t, answer{state: oslife.StateUnsupported, reason: hpReason, wait: refreshAfter}); err != nil {
			return err
		}
	}
	for _, v := range []string{VendorDell, VendorLenovo} {
		c, ok, err := s.credentialsOf(ctx, v)
		if err != nil {
			return err
		}
		if !ok {
			continue
		}
		list, err := s.due(ctx, v)
		if err != nil {
			return err
		}
		if len(list) == 0 {
			continue
		}
		n, lookErr := s.lookUp(ctx, v, c, list)
		msg := ""
		if lookErr != nil {
			msg = lookErr.Error()
			s.log.Warn("warranty: lookup stopped", "vendor", v, "error", lookErr)
		}
		outcome := audit.Success
		if lookErr != nil {
			outcome = audit.Failure
		}
		if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, `UPDATE warranty_vendor_settings SET last_at = now(), last_error = left($2, 500) WHERE vendor = $1`, v, msg); err != nil {
				return err
			}
			return s.audit.Write(ctx, tx, audit.Event{Actor: audit.Actor{Type: audit.ActorSystem, Label: "warranty lookups"}, Action: "warranty.lookup",
				Outcome: outcome, TargetType: "warranty_vendor", TargetID: v, Details: map[string]any{"assets": n}})
		}); err != nil {
			return err
		}
	}
	return nil
}

// Run makes lookups until ctx ends, and at start and daily brings every
// asset's operating system support date to the shipped table's.
func (s *Service) Run(ctx context.Context) {
	timer := time.NewTimer(firstPass)
	defer timer.Stop()
	var catalogAt time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
		}
		if s.now().Sub(catalogAt) >= 24*time.Hour {
			if err := s.assets.RefreshCatalog(ctx); err != nil {
				s.log.Warn("warranty: refreshing operating system support failed", "error", err)
			} else {
				catalogAt = s.now()
			}
		}
		if err := s.locked(ctx, s.Pass); err != nil && ctx.Err() == nil {
			s.log.Warn("warranty: a pass failed", "error", err)
		}
		timer.Reset(passEvery)
	}
}

// locked runs f unless another server holds the lock.
func (s *Service) locked(ctx context.Context, f func(context.Context) error) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var ok bool
		if err := tx.QueryRow(ctx, `SELECT pg_try_advisory_xact_lock($1)`, lock).Scan(&ok); err != nil || !ok {
			return err
		}
		return f(ctx)
	})
}

// Detail is what is known of an asset's warranty lookup.
type Detail struct {
	// Vendor is the maker with a lookup, empty when the asset's maker has none.
	Vendor string `json:"vendor,omitempty"`
	// Configured is true when that maker's credentials are entered.
	Configured   bool       `json:"configured"`
	State        string     `json:"state"`
	Reason       string     `json:"reason,omitempty"`
	StartDate    *string    `json:"startDate,omitempty"`
	EndDate      *string    `json:"endDate,omitempty"`
	ShipDate     *string    `json:"shipDate,omitempty"`
	ServiceLevel string     `json:"serviceLevel,omitempty"`
	LookedUpAt   *time.Time `json:"lookedUpAt,omitempty"`
	TableDate    string     `json:"tableDate"`
}

// Get reads an asset's lookup. Reading the asset is the permission.
func (s *Service) Get(ctx context.Context, c access.Caller, assetID uuid.UUID) (*Detail, error) {
	if _, err := s.assets.Get(ctx, c, assetID); err != nil {
		return nil, err
	}
	d := &Detail{TableDate: oslife.TableDate()}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var maker, serial, shipped string
		if err := tx.QueryRow(ctx, `SELECT a.maker_key, a.serial_key, coalesce(i.data->'warranty'->>'shipDate', '')`+targetFrom+` WHERE a.id = $1`, assetID).
			Scan(&maker, &serial, &shipped); err != nil {
			return err
		}
		d.Vendor = vendorOf(maker)
		if d.Vendor == "" {
			d.State, d.Reason = oslife.StateUnsupported, "Warranty lookups cover Dell and Lenovo computers. Enter the date by hand."
			return nil
		}
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM warranty_vendor_settings WHERE vendor = $1)`, d.Vendor).Scan(&d.Configured); err != nil {
			return err
		}
		var start, end, ship *time.Time
		var at time.Time
		err := tx.QueryRow(ctx, `SELECT state, reason, start_date, end_date, ship_date, service_level, looked_up_at FROM warranty_lookups
			WHERE asset_id = $1 AND serial_key = $2`, assetID, serial).Scan(&d.State, &d.Reason, &start, &end, &ship, &d.ServiceLevel, &at)
		switch {
		case errors.Is(err, pgx.ErrNoRows):
			d.State, d.Reason = oslife.StateUnknown, "Not looked up yet."
			switch {
			case d.Vendor == VendorHP:
				d.State, d.Reason = oslife.StateUnsupported, hpReason
			case serial == "":
				d.Reason = "The asset has no serial number."
			case !d.Configured:
				d.State, d.Reason = "unavailable", "No API credentials are entered for this maker (Settings, Warranty)."
			}
			ship = nullDate(parseDate(shipped))
		case err != nil:
			return err
		default:
			d.LookedUpAt = &at
		}
		day := func(t *time.Time) *string {
			if t == nil {
				return nil
			}
			v := t.Format(time.DateOnly)
			return &v
		}
		d.StartDate, d.EndDate, d.ShipDate = day(start), day(end), day(ship)
		return nil
	})
	return d, err
}

// Refresh looks an asset up now. It sends the serial number to the maker, so
// it takes the permission to change the asset.
func (s *Service) Refresh(ctx context.Context, c access.Caller, assetID uuid.UUID) (*Detail, error) {
	a, err := s.assets.Get(ctx, c, assetID)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, rbac.Site(a.OrganizationID, a.SiteID)); err != nil {
		return nil, err
	}
	var list []target
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+targetColumns+targetFrom+` WHERE a.id = $1`, assetID)
		if err != nil {
			return err
		}
		list, err = pgx.CollectRows(rows, scanTarget)
		return err
	}); err != nil {
		return nil, err
	}
	if len(list) != 1 || list[0].key == "" || (list[0].vendor != VendorDell && list[0].vendor != VendorLenovo) {
		return nil, apperr.Invalid("asset", "Only a Dell or Lenovo asset with a serial number can be looked up.")
	}
	t := list[0]
	// The answer is cached: an asset is not asked about twice within a minute.
	var recent bool
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM warranty_lookups WHERE asset_id = $1 AND serial_key = $2 AND looked_up_at > $3)`,
			assetID, t.key, s.now().Add(-time.Minute)).Scan(&recent)
	}); err != nil {
		return nil, err
	}
	if !recent {
		cred, ok, err := s.credentialsOf(ctx, t.vendor)
		if err != nil {
			return nil, err
		}
		if !ok {
			return nil, apperr.Invalid("asset", "No API credentials are entered for this maker (Settings, Warranty).")
		}
		_, lookErr := s.lookUp(ctx, t.vendor, cred, list)
		outcome := audit.Success
		if lookErr != nil {
			outcome = audit.Failure
		}
		if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "warranty.refresh", Outcome: outcome, OrganizationID: a.OrganizationID,
				SiteID: a.SiteID, TargetType: "asset", TargetID: assetID.String(), Details: map[string]any{"vendor": t.vendor}})
		}); err != nil {
			return nil, err
		}
		if errors.Is(lookErr, errAuth) || errors.Is(lookErr, errBusy) {
			return nil, apperr.Invalid("asset", "The lookup failed: "+lookErr.Error()+".")
		}
	}
	return s.Get(ctx, c, assetID)
}
