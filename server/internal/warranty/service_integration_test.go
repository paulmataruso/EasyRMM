//go:build integration

package warranty

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log/slog"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/assets"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

func TestLookups(t *testing.T) {
	ctx := context.Background()
	inst := testdb.New(t)
	al := audit.New(inst.DB, nil)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: bytes.Repeat([]byte{1}, secrets.KeySize)})
	if err != nil {
		t.Fatal(err)
	}
	assetSvc := assets.New(inst.DB, al)
	s := New(inst.DB, al, sealer, assetSvc, nil, slog.New(slog.NewTextHandler(io.Discard, nil)))
	pointAt(s, makers(t).URL)
	spacing = 0

	row := func(sql string, args ...any) uuid.UUID {
		t.Helper()
		var id uuid.UUID
		if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&id) }); err != nil {
			t.Fatal(err)
		}
		return id
	}
	org := row(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	site := row(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org)
	device := func(name, maker, serial string) uuid.UUID {
		t.Helper()
		d := row(`INSERT INTO devices (organization_id, site_id, name) VALUES ($1, $2, $3) RETURNING id`, org, site, name)
		if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return assets.SyncAgent(ctx, tx, d, agentproto.Inventory{
				System: agentproto.SystemInfo{Manufacturer: maker, Serial: serial},
				OS:     agentproto.OSInfo{ID: "ubuntu", Version: "24.04"},
			})
		}); err != nil {
			t.Fatal(err)
		}
		return row(`SELECT id FROM assets WHERE device_id = $1`, d)
	}
	dell := device("dell", "Dell Inc.", "tag1")
	unknown := device("dell2", "Dell Inc.", "tag2")
	lenovo := device("lenovo", "LENOVO", "PF1")
	hp := device("hp", "HP", "CZC1")

	sys := access.System("test")
	get := func(id uuid.UUID) *assets.Asset {
		t.Helper()
		a, err := assetSvc.Get(ctx, sys, id)
		if err != nil {
			t.Fatal(err)
		}
		return a
	}
	detail := func(id uuid.UUID) *Detail {
		t.Helper()
		d, err := s.Get(ctx, sys, id)
		if err != nil {
			t.Fatal(err)
		}
		return d
	}
	if a := get(dell); a.OSEOLDate == nil || *a.OSEOLDate != "2029-05-31" || a.OSSupport != "supported" {
		t.Fatalf("the lifecycle table's date: %+v", a.OSEOLDate)
	}

	// Without credentials nothing is asked; HP is unsupported.
	if err := s.Pass(ctx); err != nil {
		t.Fatal(err)
	}
	if d := detail(dell); d.State != "unavailable" || d.Configured {
		t.Fatalf("without credentials: %+v", d)
	}
	if d := detail(hp); d.State != "unsupported" || d.Reason == "" {
		t.Fatalf("hp: %+v", d)
	}

	// Refused credentials change no asset and are shown in the settings.
	if err := s.SetVendor(ctx, sys, VendorDell, VendorInput{ClientID: "id", Secret: "wrong"}); err != nil {
		t.Fatal(err)
	}
	if err := s.Pass(ctx); err != nil {
		t.Fatal(err)
	}
	st, err := s.GetSettings(ctx, sys)
	if err != nil || !st.Vendors[0].Configured || !strings.Contains(st.Vendors[0].LastError, "refused") || st.TableDate == "" {
		t.Fatalf("settings: %+v %v", st, err)
	}
	if get(dell).WarrantyExpiry != nil {
		t.Fatal("a refused lookup wrote a date")
	}

	if err := s.SetVendor(ctx, sys, VendorDell, VendorInput{ClientID: "id", Secret: "s3cret"}); err != nil {
		t.Fatal(err)
	}
	if err := s.SetVendor(ctx, sys, VendorLenovo, VendorInput{Secret: "lnv"}); err != nil {
		t.Fatal(err)
	}
	if err := s.Pass(ctx); err != nil {
		t.Fatal(err)
	}
	if a := get(dell); a.WarrantyExpiry == nil || *a.WarrantyExpiry != "2029-01-05" || a.WarrantyStatus != "active" {
		t.Fatalf("dell: %+v %q", a.WarrantyExpiry, a.WarrantyStatus)
	}
	if a := get(lenovo); a.WarrantyExpiry == nil || *a.WarrantyExpiry != "2027-02-28" {
		t.Fatalf("lenovo: %+v", a.WarrantyExpiry)
	}
	if d := detail(unknown); d.State != "unknown" {
		t.Fatalf("a tag the maker does not know: %+v", d)
	}

	// A date entered by hand wins, and the source is named.
	manual := "2030-06-01"
	a, err := assetSvc.Update(ctx, sys, dell, assets.Patch{Fields: map[string]*string{"warranty_expiry": &manual}})
	if err != nil || *a.WarrantyExpiry != manual {
		t.Fatalf("manual: %v", err)
	}
	for _, f := range a.Fields {
		if f.Field == "warranty_expiry" && f.Source != assets.SourceManual {
			t.Errorf("source %q", f.Source)
		}
	}

	// A lookup just made is served from what was kept.
	if _, err := s.Refresh(ctx, sys, lenovo); err != nil {
		t.Fatal(err)
	}

	// The secret is sealed, and only settings.manage reads or changes it.
	var sealed string
	if err := inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT sealed_secret FROM warranty_vendor_settings WHERE vendor = 'dell'`).Scan(&sealed)
	}); err != nil || strings.Contains(sealed, "s3cret") {
		t.Fatalf("stored %q %v", sealed, err)
	}
	p, err := rbac.NewPrincipal(uuid.New(), []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: org}})
	if err != nil {
		t.Fatal(err)
	}
	admin := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: p.UserID, Label: "a@example.com"})
	var forbidden *apperr.Error
	if _, err := s.GetSettings(ctx, admin); !errors.As(err, &forbidden) {
		t.Errorf("an organization admin read the settings: %v", err)
	}
	if err := s.RemoveVendor(ctx, sys, VendorLenovo); err != nil {
		t.Fatal(err)
	}
	if err := s.Reseal(ctx); err != nil {
		t.Fatal(err)
	}
	if err := assetSvc.RefreshCatalog(ctx); err != nil {
		t.Fatal(err)
	}
}
