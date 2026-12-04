//go:build integration

package bmc_test

import (
	"context"
	"crypto/rand"
	"errors"
	"io"
	"os"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/agent/redfish"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/bmc"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/hardware"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// fakeCreds is the keystore's credentials for the service: it holds accounts in memory.
type fakeCreds struct {
	f   *fx
	acc map[uuid.UUID]*keystore.Credential
	sec map[uuid.UUID]string
}

func (f *fakeCreds) CreateCredential(_ context.Context, _ access.Caller, _ string, id uuid.UUID, in keystore.CredentialInput) (*keystore.Credential, error) {
	x := &keystore.Credential{ID: uuid.New(), Kind: in.Kind, Username: in.Username, SiteID: &id, HasSecret: true}
	x.OrganizationID = f.f.acme
	f.f.id(`INSERT INTO credentials (id, organization_id, site_id, name, kind) VALUES ($1, $2, $3, 'account', $4) RETURNING id`, x.ID, x.OrganizationID, id, in.Kind)
	f.acc[x.ID] = x
	f.sec[x.ID] = in.Secret
	return x, nil
}

func (f *fakeCreds) UpdateCredential(_ context.Context, _ access.Caller, id uuid.UUID, p keystore.CredentialPatch) (*keystore.Credential, error) {
	if p.Username != nil {
		f.acc[id].Username = *p.Username
	}
	if p.Secret != nil {
		f.sec[id] = *p.Secret
	}
	return f.acc[id], nil
}

func (f *fakeCreds) GetCredential(_ context.Context, _ access.Caller, id uuid.UUID) (*keystore.Credential, error) {
	if x, ok := f.acc[id]; ok {
		return x, nil
	}
	return nil, apperr.NotFound()
}

func (f *fakeCreds) DeleteCredential(_ context.Context, _ access.Caller, id uuid.UUID) error {
	delete(f.acc, id)
	f.f.id(`DELETE FROM credentials WHERE id = $1 RETURNING id`, id)
	return nil
}

func (f *fakeCreds) ReadForReader(_ context.Context, c access.Caller, id, _ uuid.UUID) (*keystore.BMCAccount, error) {
	if !c.IsSystem() {
		return nil, apperr.Forbidden()
	}
	return &keystore.BMCAccount{Username: f.acc[id].Username, Secret: []byte(f.sec[id])}, nil
}

type step struct{ ok bool }

func (s *step) VerifyStepUp(context.Context) error {
	if s.ok {
		return nil
	}
	return errors.New("step up required")
}

type fx struct {
	t                       *testing.T
	ctx                     context.Context
	db                      *database.DB
	svc                     *bmc.Service
	creds                   *fakeCreds
	step                    *step
	acme, hq, plant, branch uuid.UUID
	admin, readOnly         access.Caller
}

func (f *fx) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fx) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fx) device(site uuid.UUID, name string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, 'linux', $4, now() - interval '1 day', now()) RETURNING id`, f.acme, site, name, key)
}

func (f *fx) user(email string, a rbac.Assignment) access.Caller {
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	p, err := rbac.NewPrincipal(id, []rbac.Assignment{a})
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

func newFx(t *testing.T) *fx {
	t.Helper()
	inst := testdb.New(t)
	f := &fx{t: t, ctx: context.Background(), db: inst.DB, step: &step{ok: true}}
	f.creds = &fakeCreds{f: f, acc: map[uuid.UUID]*keystore.Credential{}, sec: map[uuid.UUID]string{}}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	hw := hardware.New(inst.DB, 7*24*time.Hour, 730*24*time.Hour, log)
	f.svc = bmc.New(inst.DB, audit.New(inst.DB, nil), f.creds, hw, f.step, log)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.branch = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
	other := f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	f.plant = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, other)
	f.admin = f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.readOnly = f.user("ro@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	return f
}

func fixtureFile(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile("../../../agent/hardware/testdata/redfish/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func report(t *testing.T, fp string) *agentproto.RedfishReport {
	th, err := redfish.ParseThermal(fixtureFile(t, "thermal.json"))
	if err != nil {
		t.Fatal(err)
	}
	pw, _ := redfish.ParsePower(fixtureFile(t, "power.json"))
	ev, _, _ := redfish.ParseEntries(fixtureFile(t, "sel_entries.json"))
	return &agentproto.RedfishReport{Section: agentproto.Section{State: agentproto.FactRead}, Fingerprint: fp, Model: "PowerEdge", PowerState: "On", Health: "OK",
		Sensors: th, Supplies: pw, Events: ev}
}

func wantKind(t *testing.T, err error, kind apperr.Kind, what string) {
	t.Helper()
	if ae, ok := apperr.As(err); !ok || ae.Kind != kind {
		t.Fatalf("%s: got %v, want kind %d", what, err, kind)
	}
}

func TestAddress(t *testing.T) {
	for in, want := range map[string]string{
		"idrac.example.com": "idrac.example.com", " 10.0.0.5 ": "10.0.0.5", "10.0.0.5:8443": "10.0.0.5:8443",
		"[fe80::1]:443": "[fe80::1]:443", "fe80::1": "[fe80::1]", "bmc-01.lan.": "bmc-01.lan.",
	} {
		got, err := bmc.CleanAddress(in)
		if err != nil || got != want {
			t.Errorf("CleanAddress(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, in := range []string{"", "https://10.0.0.5", "10.0.0.5/redfish", "user@10.0.0.5", "10.0.0.5:0", "10.0.0.5:99999", "bad host", "-x.example.com", "a..b"} {
		if _, err := bmc.CleanAddress(in); err == nil {
			t.Errorf("CleanAddress(%q) was accepted", in)
		}
	}
}

func TestControllersEndToEnd(t *testing.T) {
	f := newFx(t)
	reader := f.device(f.hq, "reader")
	srv := f.device(f.hq, "srv-1")
	far := f.device(f.branch, "far")
	pin1 := strings.Repeat("a1", 32)
	pin2 := strings.Repeat("b2", 32)

	// Nominating a reader: write right, step-up, a computer of the site.
	wantKind(t, f.svc.SetReader(f.ctx, f.readOnly, f.hq, &reader), apperr.KindForbidden, "a read-only person nominating")
	f.step.ok = false
	if err := f.svc.SetReader(f.ctx, f.admin, f.hq, &reader); err == nil {
		t.Fatal("nominated without step-up")
	}
	f.step.ok = true
	wantKind(t, f.svc.SetReader(f.ctx, f.admin, f.hq, &far), apperr.KindInvalid, "a reader of another site")
	if err := f.svc.SetReader(f.ctx, f.admin, f.hq, &reader); err != nil {
		t.Fatal(err)
	}

	// Adding: an address that is not one, a computer of another site, no account.
	_, err := f.svc.Create(f.ctx, f.admin, f.hq, bmc.Input{Name: "x", Address: "https://x", Username: "u", Password: "p"})
	wantKind(t, err, apperr.KindInvalid, "a URL as address")
	_, err = f.svc.Create(f.ctx, f.admin, f.hq, bmc.Input{Name: "x", Address: "10.0.0.9", DeviceID: &far, Username: "u", Password: "p"})
	wantKind(t, err, apperr.KindInvalid, "a computer of another site")
	_, err = f.svc.Create(f.ctx, f.admin, f.hq, bmc.Input{Name: "x", Address: "10.0.0.9"})
	wantKind(t, err, apperr.KindInvalid, "no account")

	linked, err := f.svc.Create(f.ctx, f.admin, f.hq, bmc.Input{Name: "Rack 1 iDRAC", Address: "10.0.0.5", DeviceID: &srv, Username: "readonly", Password: "pw-1"})
	if err != nil || linked.DeviceName != "srv-1" || linked.Route != "redfish" {
		t.Fatalf("created = %+v %v", linked, err)
	}
	alone, err := f.svc.Create(f.ctx, f.admin, f.hq, bmc.Input{Name: "Spare", Address: "10.0.0.6", CredentialID: &linked.CredentialID})
	if err != nil || alone.DeviceID != nil {
		t.Fatalf("standalone = %+v %v", alone, err)
	}
	_, err = f.svc.Create(f.ctx, f.admin, f.hq, bmc.Input{Name: "Again", Address: "10.0.0.7", DeviceID: &srv, CredentialID: &linked.CredentialID})
	wantKind(t, err, apperr.KindConflict, "a second controller on one computer")
	_, err = f.svc.Create(f.ctx, f.admin, f.hq, bmc.Input{Name: "rack 1 idrac", Address: "10.0.0.8", Username: "u", Password: "p"})
	wantKind(t, err, apperr.KindConflict, "a name twice")
	if len(f.creds.acc) != 1 {
		t.Errorf("a failed save left %d accounts, want 1", len(f.creds.acc))
	}

	// The reader gets its targets with the account; another computer gets none.
	got, err := f.svc.Targets(f.ctx, reader)
	if err != nil || len(got.Targets) != 2 || got.Targets[0].Username != "readonly" || got.Targets[0].Password != "pw-1" || got.Targets[0].Address != "10.0.0.5" || got.Targets[0].Pin != "" {
		t.Fatalf("targets = %+v %v", got, err)
	}
	if none, _ := f.svc.Targets(f.ctx, srv); len(none.Targets) != 0 {
		t.Errorf("a computer that is not the reader got %d targets", len(none.Targets))
	}

	// A first reading pins the certificate and fills the linked computer.
	in := agentproto.BMCReadings{Readings: []agentproto.BMCReading{{ID: linked.ID.String(), Report: *report(t, pin1)}, {ID: alone.ID.String(), Report: *report(t, pin1)}}}
	if err := f.svc.Record(f.ctx, reader, in); err != nil {
		t.Fatal(err)
	}
	view, err := f.svc.Site(f.ctx, f.readOnly, f.hq)
	if err != nil || view.ReaderName != "reader" || view.CanManage || len(view.Items) != 2 {
		t.Fatalf("site = %+v %v", view, err)
	}
	for _, x := range view.Items {
		if x.Pin != pin1 || x.State != agentproto.FactRead || len(x.Items) == 0 || len(x.Events) == 0 || x.Model != "PowerEdge" || x.PinChanged {
			t.Errorf("%s after a reading = %+v", x.Name, x)
		}
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1 AND (item_key LIKE '%:redfish/%' OR item_key LIKE 'redfish:%')`, srv); n == 0 {
		t.Error("the linked computer holds no Redfish items")
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1`, reader); n != 0 {
		t.Errorf("the reader's own record holds %d items", n)
	}
	one, err := f.svc.ForDevice(f.ctx, f.readOnly, srv)
	if err != nil || len(one) != 1 || one[0].ID != linked.ID {
		t.Fatalf("for the device = %+v %v", one, err)
	}
	if got, _ := f.svc.Targets(f.ctx, reader); got.Targets[0].Pin != pin1 {
		t.Error("the pin is not handed to the reader")
	}

	// A reading from a computer that is not the reader, or of another site's controller, is dropped.
	stray := *report(t, pin2)
	stray.Model = "Stray"
	if err := f.svc.Record(f.ctx, srv, agentproto.BMCReadings{Readings: []agentproto.BMCReading{{ID: linked.ID.String(), Report: stray}}}); err != nil {
		t.Fatal(err)
	}
	if view, _ = f.svc.Site(f.ctx, f.admin, f.hq); view.Items[0].Model == "Stray" || view.Items[1].Model == "Stray" {
		t.Error("a reading from a computer that is not the reader was kept")
	}

	// The certificate changed: the reading fails, the old pin stays, the change is shown.
	failed := &agentproto.RedfishReport{Section: agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonBadChecksum, Detail: "the controller's certificate is not the one pinned"}, Fingerprint: pin2}
	if err := f.svc.Record(f.ctx, reader, agentproto.BMCReadings{Readings: []agentproto.BMCReading{{ID: linked.ID.String(), Report: *failed}}}); err != nil {
		t.Fatal(err)
	}
	view, _ = f.svc.Site(f.ctx, f.admin, f.hq)
	x := view.Items[0]
	if x.Name != "Rack 1 iDRAC" || x.Pin != pin1 || x.Seen != pin2 || !x.PinChanged || x.Reason != agentproto.ReasonBadChecksum || len(x.Items) != 0 {
		t.Errorf("after a changed certificate = %+v", x)
	}
	// A failed reading changes nothing on the linked computer.
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1 AND (item_key LIKE '%:redfish/%' OR item_key LIKE 'redfish:%')`, srv); n == 0 {
		t.Error("a failed reading cleared the computer's items")
	}

	// Resetting the pin: write right and step-up, audited with both certificates; the next reading pins anew.
	_, err = f.svc.ResetPin(f.ctx, f.readOnly, linked.ID)
	wantKind(t, err, apperr.KindForbidden, "a read-only person resetting the pin")
	f.step.ok = false
	if _, err := f.svc.ResetPin(f.ctx, f.admin, linked.ID); err == nil {
		t.Fatal("reset the pin without step-up")
	}
	f.step.ok = true
	if x, err := f.svc.ResetPin(f.ctx, f.admin, linked.ID); err != nil || x.Pin != "" || x.Seen != "" || x.PinChanged {
		t.Fatalf("reset = %+v %v", x, err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'bmc.pin_reset' AND details->>'was' = $1 AND details->>'seen' = $2`, pin1, pin2); n != 1 {
		t.Errorf("%d pin reset audit records", n)
	}
	if err := f.svc.Record(f.ctx, reader, agentproto.BMCReadings{Readings: []agentproto.BMCReading{{ID: linked.ID.String(), Report: *report(t, pin2)}}}); err != nil {
		t.Fatal(err)
	}
	if x, _ := f.svc.ForDevice(f.ctx, f.admin, srv); x[0].Pin != pin2 {
		t.Errorf("pinned %q, want the new certificate", x[0].Pin)
	}

	// Changing the address pins anew; unlinking keeps the record; a new password reaches the keystore.
	addr, standalone, pw := "10.0.0.50", "", "pw-2"
	x2, err := f.svc.Update(f.ctx, f.admin, linked.ID, bmc.Patch{Address: &addr, DeviceID: &standalone, Password: &pw})
	if err != nil || x2.Pin != "" || x2.DeviceID != nil || x2.Address != "10.0.0.50" || f.creds.sec[linked.CredentialID] != "pw-2" {
		t.Fatalf("update = %+v %v", x2, err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action IN ('bmc.create', 'bmc.update', 'site.bmc_reader') AND details::text LIKE '%pw-%'`); n != 0 {
		t.Error("a password is in the audit log")
	}

	// Taking the reader back stops the targets; removing a controller keeps its account.
	if err := f.svc.SetReader(f.ctx, f.admin, f.hq, nil); err != nil {
		t.Fatal(err)
	}
	if got, _ := f.svc.Targets(f.ctx, reader); len(got.Targets) != 0 {
		t.Error("targets after the reader was taken back")
	}
	wantKind(t, f.svc.Delete(f.ctx, f.readOnly, alone.ID), apperr.KindForbidden, "a read-only person removing")
	if err := f.svc.Delete(f.ctx, f.admin, alone.ID); err != nil {
		t.Fatal(err)
	}
	if view, _ = f.svc.Site(f.ctx, f.admin, f.hq); len(view.Items) != 1 || len(f.creds.acc) != 1 {
		t.Errorf("after removing: %d controllers, %d accounts", len(view.Items), len(f.creds.acc))
	}
	// Another organization's person sees nothing of the site.
	stranger := f.user("x@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.id(`INSERT INTO organizations (name) VALUES ('Initech') RETURNING id`)})
	if _, err := f.svc.Site(f.ctx, stranger, f.hq); err == nil {
		t.Error("another organization's person read the site's list")
	}
}
