//go:build integration

package policy

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/fwpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/firewall"
)

type fixture struct {
	t    *testing.T
	ctx  context.Context
	db   *database.DB
	jobs *jobs.Service
	chg  *changes.Service
	fw   *fwpolicy.Service
	acme uuid.UUID
	hq   uuid.UUID
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	f.jobs = jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	f.chg = changes.New(inst.DB, f.jobs, logger, log)
	f.fw = fwpolicy.New(inst.DB, f.chg)
	// The way app.go joins them: the firewall's change jobs, then the wizard.
	firewall.RegisterChanges(f.chg, f.jobs)
	New(inst.DB, f.jobs).Register(f.chg, f.fw)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	return f
}

func (f *fixture) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fixture) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) str(sql string, args ...any) string {
	f.t.Helper()
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&s) }); err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *fixture) admin() access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ('admin@example.com', 'admin') RETURNING id`)
	as := rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme}
	f.exec(`INSERT INTO role_assignments (user_id, role, organization_id) VALUES ($1, $2, $3)`, id, string(as.Role), f.acme)
	p, err := rbac.NewPrincipal(id, []rbac.Assignment{as})
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: "admin@example.com"})
}

func (f *fixture) device(name string) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	id := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, 'windows', $4, now(), now()) RETURNING id`, f.acme, f.hq, name, key)
	// The agent lists what it takes: parameters and native jobs.
	f.exec(`UPDATE devices SET agent_version = '1.0.0', agent_sha256 = repeat('a', 64), agent_accepts = $2, agent_accepts_build = repeat('a', 64) WHERE id = $1`,
		id, []string{agentproto.CapJobParams, agentproto.CapJobNative})
	return id
}

// finish runs a job on a device from start to result, as the agent does.
func (f *fixture) finish(c access.Caller, j *jobs.Job, device uuid.UUID, stdout string) {
	f.t.Helper()
	got, err := f.jobs.GetJob(f.ctx, c, j.ID)
	if err != nil {
		f.t.Fatal(err)
	}
	var run uuid.UUID
	for _, r := range got.Runs {
		if r.DeviceID == device {
			run = r.ID
		}
	}
	if run == uuid.Nil {
		f.t.Fatalf("no run of %s on %s", j.ID, device)
	}
	if _, err := f.jobs.Start(f.ctx, device, run); err != nil {
		f.t.Fatal(err)
	}
	zero := 0
	if err := f.jobs.Result(f.ctx, device, run, agentproto.ResultRequest{Status: jobs.StatusSucceeded, ExitCode: &zero, Stdout: stdout}); err != nil {
		f.t.Fatal(err)
	}
}

func hostLine(ok bool, data, errCode string) string {
	e := "null"
	if errCode != "" {
		e = `{"code":"` + errCode + `","message":"The computer said no."}`
	}
	return "output\n" + winmod.ResultPrefix + `{"ok":` + map[bool]string{true: "true", false: "false"}[ok] + `,"version":1,"data":` + data + `,"error":` + e + "}\n"
}

func (f *fixture) status(op uuid.UUID) string {
	return f.str(`SELECT status FROM device_changes WHERE id = $1`, op)
}

// params is what a job was made to send the computer.
func (f *fixture) params(j *jobs.Job) map[string]json.RawMessage {
	f.t.Helper()
	var m map[string]json.RawMessage
	if err := json.Unmarshal([]byte(f.str(`SELECT params::text FROM jobs WHERE id = $1`, j.ID)), &m); err != nil {
		f.t.Fatal(err)
	}
	return m
}

const emptyPreview = `{"before":{},"after":{},"changes":[],"listening":[],"willBlock":[],"sessions":[],"bridges":[],"existingAllows":[],"unparsed":[],"reloadDrops":[],"warnings":[],"refusals":[]}`

// The Windows wizard through the server: preview, apply (refused and armed), keep, undo with the saved policy the server sends, keep of the
// undo, and the settled changes the server names so that the computer drops its records of them.
func TestWindowsPolicyWizardThroughTheServer(t *testing.T) {
	f := newFixture(t)
	admin := f.admin()
	win := f.device("HQ-WIN")
	spec := fwpolicy.Spec{OpID: uuid.New(), Services: []fwpolicy.Allow{{ID: "https", From: "any"}}, Management: []string{"10.20.0.0/24"}, RevertMinutes: 5}

	preview := func(s fwpolicy.Spec) *fwpolicy.Previewed {
		t.Helper()
		pv, err := f.fw.Preview(f.ctx, admin, win, s)
		if err != nil {
			if e, ok := apperr.As(err); ok {
				t.Fatalf("preview: %v %+v", err, e.Fields)
			}
			t.Fatal(err)
		}
		if pv.Job.Kind != jobs.KindWindowsFirewall {
			t.Errorf("the preview job is of kind %s", pv.Job.Kind)
		}
		f.finish(admin, pv.Job, win, hostLine(true, emptyPreview, ""))
		if got := f.status(s.OpID); got != "previewed" {
			t.Fatalf("the preview is %q", got)
		}
		return pv
	}

	// First operation: the computer turns the apply down, so nothing changed and the change is refused.
	pv := preview(spec)
	job, err := f.fw.Apply(f.ctx, admin, win, spec.OpID, pv.SpecSha, "hq-win")
	if err != nil {
		t.Fatal(err)
	}
	if got := f.status(spec.OpID); got != "armed" {
		t.Fatalf("the change is %q once the apply job exists", got)
	}
	var clean []string
	if err := json.Unmarshal(f.params(job)["clean"], &clean); err != nil || len(clean) != 0 {
		t.Errorf("a computer with no settled changes is told to drop %v (%v)", clean, err)
	}
	f.finish(admin, job, win, hostLine(false, "null", "no_way_in"))
	if got := f.status(spec.OpID); got != "refused" {
		t.Fatalf("a refused apply left the change %q", got)
	}
	refused := spec.OpID
	f.exec(`UPDATE device_changes SET closed_at = now() - interval '1 hour' WHERE id = $1`, refused)

	// Second operation: armed by the computer, then kept (by the change_control job, the one way to keep a Windows change).
	spec2 := spec
	spec2.OpID = uuid.New()
	pv2 := preview(spec2)
	job, err = f.fw.Apply(f.ctx, admin, win, spec2.OpID, pv2.SpecSha, "HQ-WIN")
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(f.params(job)["clean"], &clean); err != nil || len(clean) != 1 || clean[0] != refused.String() {
		t.Errorf("the settled change is not named to the computer: %v (%v)", clean, err)
	}
	saved := `{"kind":"apply","opId":"` + spec2.OpID.String() + `","profiles":["Public"],"created":["EasyRMM-P-` + spec2.OpID.String()[:8] + `-01"],"disabled":[]}`
	armed := `{"change":{"state":"armed","deadlineUtc":"` + time.Now().Add(5*time.Minute).UTC().Format(time.RFC3339Nano) + `","kind":"apply","saved":` + saved + `}}`
	f.finish(admin, job, win, hostLine(true, armed, ""))
	if got := f.status(spec2.OpID); got != "armed" {
		t.Fatalf("after the computer armed it: %q", got)
	}
	_, keep, err := f.chg.Keep(f.ctx, admin, win, spec2.OpID)
	if err != nil || keep == nil {
		t.Fatalf("keep: %v", err)
	}
	if keep.Kind != firewall.KindChange {
		t.Errorf("the keep job is of kind %s, want %s", keep.Kind, firewall.KindChange)
	}
	f.finish(admin, keep, win, hostLine(true, `{"verb":"keep","opId":"`+spec2.OpID.String()+`","code":"kept","reason":"","state":"kept","deadlineUtc":"","kind":"apply","saved":`+saved+`}`, ""))
	if got := f.status(spec2.OpID); got != "kept" {
		t.Fatalf("after the keep: %q", got)
	}

	// The undo: the server sends what the computer saved when it kept the policy (the computer's own record is gone within minutes).
	undo, err := f.fw.Undo(f.ctx, admin, win, "HQ-WIN")
	if err != nil {
		t.Fatal(err)
	}
	p := f.params(undo)
	var sent struct {
		Kind    string `json:"kind"`
		Created []string
	}
	if raw, ok := p["saved"]; !ok {
		t.Fatalf("the undo does not carry the saved policy: %s", f.str(`SELECT params::text FROM jobs WHERE id = $1`, undo.ID))
	} else if err := json.Unmarshal(raw, &sent); err != nil || sent.Kind != "apply" || len(sent.Created) != 1 {
		t.Errorf("the undo carries %s", raw)
	}
	var undoes string
	_ = json.Unmarshal(p["undoes"], &undoes)
	if undoes != spec2.OpID.String() {
		t.Errorf("the undo names %q, want %s", undoes, spec2.OpID)
	}
	var undoOp string
	_ = json.Unmarshal(p["opId"], &undoOp)
	undoID := uuid.MustParse(undoOp)
	undoSaved := `{"kind":"undo","opId":"` + undoOp + `","undoes":"` + spec2.OpID.String() + `","removed":[]}`
	f.finish(admin, undo, win, hostLine(true, `{"change":{"state":"armed","deadlineUtc":"`+time.Now().Add(5*time.Minute).UTC().Format(time.RFC3339Nano)+`","kind":"undo","saved":`+undoSaved+`}}`, ""))
	if got := f.status(undoID); got != "armed" {
		t.Fatalf("the undo is %q", got)
	}
	_, keepUndo, err := f.chg.Keep(f.ctx, admin, win, undoID)
	if err != nil || keepUndo == nil {
		t.Fatalf("keep of the undo: %v", err)
	}
	f.finish(admin, keepUndo, win, hostLine(true, `{"verb":"keep","opId":"`+undoOp+`","code":"kept","reason":"","state":"kept","deadlineUtc":"","kind":"undo","saved":`+undoSaved+`}`, ""))
	if got := f.status(spec2.OpID); got != "undone" {
		t.Errorf("the policy a kept undo took away is %q, want undone", got)
	}
	// With the policy undone there is none left to undo.
	if _, err := f.fw.Undo(f.ctx, admin, win, "HQ-WIN"); err == nil || !strings.Contains(err.Error(), "no kept firewall policy") {
		t.Errorf("a second undo: %v", err)
	}
}
