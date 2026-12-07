//go:build integration

package fwpolicy

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// fakeBackend records what the service asks of a module.
type fakeBackend struct {
	ports     HostPorts
	portsErr  error
	previews  []Request
	applies   []Request
	undone    []changes.Change
	readPerm  rbac.Permission
	portCalls int
}

func (f *fakeBackend) ReadPerm() rbac.Permission { return f.readPerm }
func (f *fakeBackend) Ports(context.Context, access.Caller, *devices.Device) (HostPorts, error) {
	f.portCalls++
	return f.ports, f.portsErr
}
func (f *fakeBackend) PreviewJob(_ context.Context, _ access.Caller, r Request) (*jobs.Job, error) {
	f.previews = append(f.previews, r)
	return &jobs.Job{}, nil
}
func (f *fakeBackend) ApplyJob(_ context.Context, _ access.Caller, r Request) (*jobs.Job, error) {
	f.applies = append(f.applies, r)
	return &jobs.Job{}, nil
}
func (f *fakeBackend) UndoJob(_ context.Context, _ access.Caller, _ *devices.Device, k changes.Change) (*jobs.Job, error) {
	f.undone = append(f.undone, k)
	return &jobs.Job{}, nil
}

type fx struct {
	t      *testing.T
	ctx    context.Context
	db     *database.DB
	svc    *Service
	ch     *changes.Service
	be     *fakeBackend
	org    uuid.UUID
	site   uuid.UUID
	device uuid.UUID
	admin  access.Caller
}

func newFx(t *testing.T, platform string) *fx {
	t.Helper()
	inst := testdb.New(t)
	f := &fx{t: t, ctx: context.Background(), db: inst.DB, be: &fakeBackend{readPerm: rbac.PermDeviceView}}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	js := jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	f.ch = changes.New(inst.DB, js, logger, log)
	f.svc = New(inst.DB, f.ch)
	f.svc.RegisterBackend(platform, f.be)
	f.org = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.site = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.org)
	f.device = f.id(`INSERT INTO devices (organization_id, site_id, name, platform) VALUES ($1, $2, 'srv-01', $3) RETURNING id`, f.org, f.site, platform)
	f.admin = f.user("admin@acme.test", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.org})
	return f
}

func (f *fx) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fx) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	for _, a := range as {
		var org *uuid.UUID
		if a.OrganizationID != uuid.Nil {
			org = &a.OrganizationID
		}
		if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
			_, err := tx.Exec(f.ctx, `INSERT INTO role_assignments (user_id, role, organization_id) VALUES ($1, $2, $3)`, id, string(a.Role), org)
			return err
		}); err != nil {
			f.t.Fatal(err)
		}
	}
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

// record stores a computer's preview the way a module's recorder does.
func (f *fx) record(op uuid.UUID, sha string, spec Spec, preview any) {
	f.t.Helper()
	sb, _ := json.Marshal(spec)
	pb, _ := json.Marshal(preview)
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.RecordPreview(f.ctx, tx, f.device, op, sha, sb, pb)
	}); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fx) preview(spec Spec) *Previewed {
	f.t.Helper()
	p, err := f.svc.Preview(f.ctx, f.admin, f.device, spec)
	if err != nil {
		f.t.Fatal(err)
	}
	return p
}

func TestPreviewApplyUndo(t *testing.T) {
	f := newFx(t, fwcatalog.Linux)
	f.be.ports = HostPorts{SSH: []string{"2222"}}
	op := uuid.New()
	p := f.preview(Spec{OpID: op, Services: []Allow{{ID: "ssh"}, {ID: "https"}}})
	if got := portsOf(f.be.previews[0].Resolved, "ssh"); len(got) != 1 || got[0] != "2222" {
		t.Fatalf("the job was built on ports %v, want the host's 2222", got)
	}
	// No preview stored yet.
	if _, err := f.svc.Apply(f.ctx, f.admin, f.device, op, p.SpecSha, "srv-01"); code(err) != changes.CodePreviewRequired {
		t.Fatalf("apply before the host answered: %v", err)
	}
	f.record(op, p.SpecSha, p.Spec, map[string]any{"backend": "nftables"})
	// The wizard reads the preview from Recent; the list of changes leaves previewed rows out.
	if st, err := f.svc.Get(f.ctx, f.admin, f.device); err != nil || len(st.Recent) != 1 || st.Recent[0].ID != op || st.Recent[0].Preview == nil || st.Open != nil || st.Current != nil {
		t.Fatalf("the preview is not shown: %+v %v", st, err)
	}

	// Typed name.
	if _, err := f.svc.Apply(f.ctx, f.admin, f.device, op, p.SpecSha, "other"); code(err) != "validation_failed" {
		t.Fatalf("wrong name: %v", err)
	}
	// specSha mismatch.
	if _, err := f.svc.Apply(f.ctx, f.admin, f.device, op, "deadbeef", "srv-01"); code(err) != "spec_changed" {
		t.Fatalf("wrong hash: %v", err)
	}
	// Step-up is the API's; permission is here.
	viewer := f.user("v@acme.test", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.org})
	if _, err := f.svc.Apply(f.ctx, viewer, f.device, op, p.SpecSha, "srv-01"); err == nil {
		t.Fatal("a viewer applied")
	}
	// Ports changed on the host since the preview: a new preview is needed.
	f.be.ports = HostPorts{SSH: []string{"22"}}
	if _, err := f.svc.Apply(f.ctx, f.admin, f.device, op, p.SpecSha, "srv-01"); code(err) != "spec_changed" {
		t.Fatalf("ports changed: %v", err)
	}
	f.be.ports = HostPorts{SSH: []string{"2222"}}

	// Too old.
	f.svc.now = func() time.Time { return time.Now().Add(changes.PreviewValid + time.Minute) }
	if _, err := f.svc.Apply(f.ctx, f.admin, f.device, op, p.SpecSha, "srv-01"); code(err) != changes.CodePreviewRequired {
		t.Fatalf("old preview: %v", err)
	}
	f.svc.now = time.Now

	if _, err := f.svc.Apply(f.ctx, f.admin, f.device, op, p.SpecSha, " SRV-01 "); err != nil {
		t.Fatal(err)
	}
	r := f.be.applies[0]
	if r.Change == nil || !r.Change.NeedPreview || r.Change.Module != Module || r.Change.WindowSeconds != 600 || r.Change.SpecSha != p.SpecSha {
		t.Fatalf("change ref %+v", r.Change)
	}
	// A preview of a re-used operation is refused once the change is armed or used.
	f.exec(`UPDATE device_changes SET status = 'kept', kept_at = now() WHERE id = $1`, op)
	if _, err := f.svc.Apply(f.ctx, f.admin, f.device, op, p.SpecSha, "srv-01"); code(err) != changes.CodePreviewRequired {
		t.Fatalf("second apply: %v", err)
	}

	st, err := f.svc.Get(f.ctx, f.admin, f.device)
	if err != nil || !st.Available || st.Current == nil || st.Current.ID != op || st.Open != nil || len(st.Recent) != 1 {
		t.Fatalf("state %+v %v", st, err)
	}
	// Undo: name, then the backend gets the kept change.
	if _, err := f.svc.Undo(f.ctx, f.admin, f.device, "nope"); code(err) != "validation_failed" {
		t.Fatalf("undo name: %v", err)
	}
	if _, err := f.svc.Undo(f.ctx, f.admin, f.device, "srv-01"); err != nil || len(f.be.undone) != 1 || f.be.undone[0].ID != op {
		t.Fatalf("undo: %v %v", err, f.be.undone)
	}
	if _, err := f.svc.Undo(f.ctx, viewer, f.device, "srv-01"); err == nil {
		t.Fatal("a viewer undid")
	}
}

func (f *fx) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, sql, args...)
		return err
	}); err != nil {
		f.t.Fatal(err)
	}
}

func TestApplyRefusals(t *testing.T) {
	f := newFx(t, fwcatalog.Windows)
	f.be.ports = HostPorts{RDP: []string{"3390"}}
	cases := map[string]struct {
		preview any
		want    string
	}{
		"host refusal":    {map[string]any{"refusals": []any{map[string]any{"code": "no_way_in", "message": "x"}}}, "no_way_in"},
		"cut session":     {map[string]any{"sessions": []any{map[string]any{"protocol": "tcp", "port": "3390", "from": "1.1.1.1", "covered": false}}}, "would_cut_session"},
		"unacknowledged":  {map[string]any{"unparsed": []any{map[string]any{"id": "x1"}}}, "unacknowledged_rules"},
		"unreadable body": {[]any{1}, "preview_required"},
	}
	for name, c := range cases {
		op := uuid.New()
		p := f.preview(Spec{OpID: op, Services: []Allow{{ID: "rdp", From: FromAny}}})
		f.record(op, p.SpecSha, p.Spec, c.preview)
		if _, err := f.svc.Apply(f.ctx, f.admin, f.device, op, p.SpecSha, "srv-01"); code(err) != c.want {
			t.Errorf("%s: %v, want %s", name, err, c.want)
		}
	}
	if len(f.be.applies) != 0 {
		t.Fatal("a refused apply reached the backend")
	}
	// The same preview, acknowledged, goes through (the host state is shown unchanged).
	op := uuid.New()
	p := f.preview(Spec{OpID: op, Services: []Allow{{ID: "rdp", From: FromAny}}, Acknowledged: []string{"x1"}})
	f.record(op, p.SpecSha, p.Spec, map[string]any{"unparsed": []any{map[string]any{"id": "x1"}}})
	if _, err := f.svc.Apply(f.ctx, f.admin, f.device, op, p.SpecSha, "srv-01"); err != nil {
		t.Fatal(err)
	}
	if got := portsOf(f.be.applies[0].Resolved, "rdp"); len(got) == 0 || got[0] != "3390" {
		t.Fatalf("rdp on %v", got)
	}
}

func TestPreviewRefusals(t *testing.T) {
	f := newFx(t, fwcatalog.Linux)
	// ssh needs the host's ports: none known means no preview, not 22.
	if _, err := f.svc.Preview(f.ctx, f.admin, f.device, Spec{OpID: uuid.New(), Services: []Allow{{ID: "ssh"}}}); code(err) != "ports_unknown" {
		t.Fatalf("no ports: %v", err)
	}
	if _, err := f.svc.Preview(f.ctx, f.admin, f.device, Spec{Services: []Allow{{ID: "https"}}}); err == nil {
		t.Fatal("a preview without an operation ID")
	}
	if _, err := f.svc.Preview(f.ctx, f.admin, f.device, Spec{OpID: uuid.New(), Services: []Allow{{ID: "nope"}}}); err == nil {
		t.Fatal("an unknown service")
	}
	nobody := f.user("n@acme.test")
	if _, err := f.svc.Preview(f.ctx, nobody, f.device, Spec{OpID: uuid.New()}); err == nil {
		t.Fatal("a stranger previewed")
	}
	if len(f.be.previews) != 0 {
		t.Fatal("a refused preview reached the backend")
	}
	// Re-previewing the same operation replaces the stored preview; a used one is refused.
	op := uuid.New()
	p := f.preview(Spec{OpID: op, Services: []Allow{{ID: "https"}}})
	f.record(op, p.SpecSha, p.Spec, map[string]any{})
	f.record(op, p.SpecSha, p.Spec, map[string]any{"warnings": []any{}})
	f.exec(`UPDATE device_changes SET status = 'kept' WHERE id = $1`, op)
	sb, _ := json.Marshal(p.Spec)
	err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.RecordPreview(f.ctx, tx, f.device, op, p.SpecSha, sb, sb)
	})
	if err == nil {
		t.Fatal("a used operation took a preview")
	}
	err = f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.RecordPreview(f.ctx, tx, f.device, uuid.New(), "x", sb, json.RawMessage(`{`))
	})
	if err == nil {
		t.Fatal("an invalid preview was stored")
	}
}

func TestNoBackendAndOpenChange(t *testing.T) {
	f := newFx(t, fwcatalog.Linux)
	win := f.id(`INSERT INTO devices (organization_id, site_id, name, platform) VALUES ($1, $2, 'w1', 'windows') RETURNING id`, f.org, f.site)
	if _, err := f.svc.Preview(f.ctx, f.admin, win, Spec{OpID: uuid.New()}); code(err) != "not_available" {
		t.Fatalf("no backend: %v", err)
	}
	st, err := f.svc.Get(f.ctx, f.admin, win)
	if err != nil || st.Available {
		t.Fatalf("%+v %v", st, err)
	}
	if _, err := f.svc.Undo(f.ctx, f.admin, f.device, "srv-01"); code(err) != "no_policy" {
		t.Fatalf("undo with nothing kept: %v", err)
	}
	op := uuid.New()
	f.exec(`INSERT INTO device_changes (id, organization_id, site_id, device_id, module, kind, status, armed_at) VALUES ($1, $2, $3, $4, 'linux_ssh', 'manual', 'armed', now())`,
		op, f.org, f.site, f.device)
	if _, err := f.svc.Undo(f.ctx, f.admin, f.device, "srv-01"); code(err) != changes.CodeRevertPending {
		t.Fatalf("undo during an open change: %v", err)
	}
	st, err = f.svc.Get(f.ctx, f.admin, f.device)
	if err != nil || st.Open == nil || st.Open.ID != op {
		t.Fatalf("%+v %v", st, err)
	}
}
