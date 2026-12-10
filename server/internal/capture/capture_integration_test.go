//go:build integration

package capture

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"os"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fixture struct {
	t     *testing.T
	ctx   context.Context
	db    *database.DB
	jobs  *jobs.Service
	svc   *Service
	audit *audit.Logger
	acme  uuid.UUID
	hq    uuid.UUID
	oth   uuid.UUID
	now   time.Time
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB, now: time.Now()}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	f.audit = audit.New(inst.DB, time.Now)
	f.jobs = jobs.New(inst.DB, f.audit, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	svc, err := New(inst.DB, f.jobs, f.audit, t.TempDir(), 0)
	if err != nil {
		t.Fatal(err)
	}
	f.svc = svc
	svc.now = func() time.Time { return f.now }
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.oth = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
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

func (f *fixture) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fixture) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	for _, a := range as {
		var org, site *uuid.UUID
		if a.OrganizationID != uuid.Nil {
			org = &a.OrganizationID
		}
		if a.SiteID != uuid.Nil {
			site = &a.SiteID
		}
		f.exec(`INSERT INTO role_assignments (user_id, role, organization_id, site_id) VALUES ($1, $2, $3, $4)`, id, string(a.Role), org, site)
	}
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

func (f *fixture) device(site uuid.UUID, name, platform string) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	id := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ((SELECT organization_id FROM sites WHERE id = $1), $1, $2, $2, $3, $4, now(), now()) RETURNING id`, site, name, platform, key)
	build := "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	f.exec(`UPDATE devices SET agent_version = '1.0.0', agent_sha256 = $2, agent_accepts = $3, agent_accepts_build = $2 WHERE id = $1`, id, build,
		[]string{agentproto.CapJobParams, agentproto.CapJobNative, agentproto.CapCapture})
	return id
}

func gz(t *testing.T, b []byte) []byte {
	t.Helper()
	var out bytes.Buffer
	w := gzip.NewWriter(&out)
	_, _ = w.Write(b)
	_ = w.Close()
	return out.Bytes()
}

func sum(b []byte) string { s := sha256.Sum256(b); return hex.EncodeToString(s[:]) }

func (f *fixture) auditCount(action string) int {
	return f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, action)
}

func TestCaptureLifecycle(t *testing.T) {
	f := newFixture(t)
	admin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	other := f.user("other@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.oth})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	win := f.device(f.hq, "HQ-WIN", "windows")

	in := StartInput{InterfaceID: "eth0", Host: "10.0.0.5", Port: 443, Protocol: "tcp", DurationSeconds: 60, MaxBytes: 4 << 20}
	// Without capture.run, or at another site, nothing starts.
	if _, err := f.svc.Start(f.ctx, tech, lnx, in); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a technician: %v", err)
	}
	if _, err := f.svc.Start(f.ctx, other, lnx, in); !errors.Is(err, apperr.ErrNotFound) && !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("another site: %v", err)
	}
	// Bad input is refused before anything is made.
	if _, err := f.svc.Start(f.ctx, admin, lnx, StartInput{InterfaceID: "-w", DurationSeconds: 60, MaxBytes: 4 << 20}); err == nil {
		t.Fatal("an interface that is an option must be refused")
	}
	if _, err := f.svc.Start(f.ctx, admin, win, StartInput{BPF: "tcp", DurationSeconds: 60, MaxBytes: 4 << 20}); err == nil {
		t.Fatal("a raw filter on Windows must be refused")
	}
	if f.count(`SELECT count(*) FROM packet_captures`) != 0 {
		t.Fatal("a refused capture left a row")
	}

	c, err := f.svc.Start(f.ctx, admin, lnx, in)
	if err != nil {
		t.Fatal(err)
	}
	if c.State != StateRunning || c.Filter != "host 10.0.0.5 and port 443 and tcp" {
		t.Fatalf("%+v", c)
	}
	if f.count(`SELECT count(*) FROM jobs WHERE kind = 'packet_capture'`) != 1 || f.auditCount(AuditStart) != 1 {
		t.Fatal("the capture made no job or no audit record")
	}
	// One at a time.
	if _, err := f.svc.Start(f.ctx, admin, lnx, in); err == nil || !errors.Is(err, apperr.Conflict("capture_active", "")) {
		t.Fatalf("a second capture: %v", err)
	}
	// The agent asks how it stands.
	st, err := f.svc.AgentStatus(f.ctx, lnx, c.ID)
	if err != nil || st.State != agentproto.CaptureStateRunning || st.Received != 0 {
		t.Fatalf("%+v %v", st, err)
	}
	// Another computer's agent cannot see it.
	if st, _ := f.svc.AgentStatus(f.ctx, win, c.ID); st.State != agentproto.CaptureStateDeleted {
		t.Fatalf("another agent: %+v", st)
	}
	if err := f.svc.AgentChunk(f.ctx, win, c.ID, 0, gz(t, []byte("x"))); err == nil {
		t.Fatal("another computer's agent sent a chunk")
	}

	// Stop, then the upload: two chunks, one dropped and resent, one at a wrong offset.
	if _, err := f.svc.Stop(f.ctx, admin, c.ID); err != nil {
		t.Fatal(err)
	}
	if st, _ := f.svc.AgentStatus(f.ctx, lnx, c.ID); st.State != agentproto.CaptureStateStopping {
		t.Fatalf("after stop: %+v", st)
	}
	data := bytes.Repeat([]byte("packet"), 1000)
	if err := f.svc.AgentChunk(f.ctx, lnx, c.ID, 10, gz(t, data)); !errors.Is(err, ErrOffset) {
		t.Fatalf("a chunk at a wrong offset: %v", err)
	}
	if err := f.svc.AgentChunk(f.ctx, lnx, c.ID, 0, []byte("not gzip")); err == nil {
		t.Fatal("a chunk that is not gzip")
	}
	if err := f.svc.AgentChunk(f.ctx, lnx, c.ID, 0, gz(t, data[:3000])); err != nil {
		t.Fatal(err)
	}
	st, _ = f.svc.AgentStatus(f.ctx, lnx, c.ID)
	if st.State != agentproto.CaptureStateUploading || st.Received != 3000 {
		t.Fatalf("mid-upload: %+v", st)
	}
	// A repeat of the first chunk (a lost answer) is refused, the status says where to go on.
	if err := f.svc.AgentChunk(f.ctx, lnx, c.ID, 0, gz(t, data[:3000])); !errors.Is(err, ErrOffset) {
		t.Fatalf("a repeated chunk: %v", err)
	}
	if err := f.svc.AgentChunk(f.ctx, lnx, c.ID, 3000, gz(t, data[3000:])); err != nil {
		t.Fatal(err)
	}
	// A damaged upload fails the capture.
	if err := f.svc.AgentDone(f.ctx, lnx, c.ID, agentproto.CaptureDone{Size: int64(len(data)), SHA256: sum([]byte("other"))}); err != nil {
		t.Fatal(err)
	}
	got, _ := f.svc.Get(f.ctx, admin, c.ID)
	if got.State != StateFailed || got.Error == "" {
		t.Fatalf("a hash mismatch: %+v", got)
	}
	if f.auditCount(AuditFailed) != 1 {
		t.Fatal("no audit record for the failure")
	}
	// Open of a failed capture is refused.
	if _, err := f.svc.Open(f.ctx, admin, c.ID, "view"); err == nil {
		t.Fatal("a failed capture opened")
	}

	// A good one.
	c2, err := f.svc.Start(f.ctx, admin, lnx, StartInput{InterfaceID: "any", DurationSeconds: 60, MaxBytes: 4 << 20, HeadersOnly: true})
	if err != nil {
		t.Fatal(err)
	}
	if c2.SnapLen != agentproto.CaptureHeadersSnap {
		t.Fatalf("headers only: %d", c2.SnapLen)
	}
	if err := f.svc.AgentChunk(f.ctx, lnx, c2.ID, 0, gz(t, data)); err != nil {
		t.Fatal(err)
	}
	done := agentproto.CaptureDone{Size: int64(len(data)), SHA256: sum(data), Packets: 9, Ended: "duration"}
	if err := f.svc.AgentDone(f.ctx, lnx, c2.ID, done); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.AgentDone(f.ctx, lnx, c2.ID, done); err != nil {
		t.Fatalf("done sent twice: %v", err)
	}
	got, _ = f.svc.Get(f.ctx, admin, c2.ID)
	if got.State != StateReady || got.Packets == nil || *got.Packets != 9 || got.EndedBy != "duration" || got.SHA256 == nil || *got.SHA256 != sum(data) {
		t.Fatalf("%+v", got)
	}
	if got.ExpiresAt.Sub(*got.FinishedAt) != DefaultRetention {
		t.Fatalf("retention: %v", got.ExpiresAt.Sub(*got.FinishedAt))
	}
	// Reading needs capture.view and is audited; a technician and another site cannot.
	if _, err := f.svc.Open(f.ctx, tech, c2.ID, "view"); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a technician opened it: %v", err)
	}
	if _, err := f.svc.Open(f.ctx, other, c2.ID, "view"); err == nil {
		t.Fatal("another site opened it")
	}
	o, err := f.svc.Open(f.ctx, admin, c2.ID, "view")
	if err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(o.Path); !bytes.Equal(b, data) {
		t.Fatal("the stored file differs")
	}
	if _, err := f.svc.Open(f.ctx, admin, c2.ID, "download"); err != nil {
		t.Fatal(err)
	}
	if f.auditCount(AuditView) != 1 || f.auditCount(AuditDownload) != 1 || f.auditCount(AuditFinished) != 1 {
		t.Fatalf("audit: view %d download %d finished %d", f.auditCount(AuditView), f.auditCount(AuditDownload), f.auditCount(AuditFinished))
	}
	list, err := f.svc.List(f.ctx, admin, lnx)
	if err != nil || len(list) != 2 {
		t.Fatalf("%v %d", err, len(list))
	}
	if _, err := f.svc.List(f.ctx, tech, lnx); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a technician listed: %v", err)
	}

	// Delete removes the file and the row, and is audited.
	if err := f.svc.Delete(f.ctx, tech, c2.ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a technician deleted: %v", err)
	}
	if err := f.svc.Delete(f.ctx, admin, c2.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(o.Path); !os.IsNotExist(err) {
		t.Fatal("the file is still there")
	}
	if f.auditCount(AuditDelete) != 1 {
		t.Fatal("no audit record for the delete")
	}
	if st, _ := f.svc.AgentStatus(f.ctx, lnx, c2.ID); st.State != agentproto.CaptureStateDeleted {
		t.Fatalf("after delete: %+v", st)
	}
}

func TestSizeLimitAndSweep(t *testing.T) {
	f := newFixture(t)
	admin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	lnx := f.device(f.hq, "HQ-LNX", "linux")

	c, err := f.svc.Start(f.ctx, admin, lnx, StartInput{InterfaceID: "eth0", DurationSeconds: 60, MaxBytes: agentproto.CaptureMinBytes})
	if err != nil {
		t.Fatal(err)
	}
	// A file far past its limit is refused and fails the capture.
	big := make([]byte, agentproto.CaptureChunk)
	var sent int64
	for i := 0; i < 20 && err == nil; i++ {
		err = f.svc.AgentChunk(f.ctx, lnx, c.ID, sent, gz(t, big))
		sent += int64(len(big))
	}
	if !errors.Is(err, ErrTooLarge) {
		t.Fatalf("an oversize upload: %v", err)
	}
	got, _ := f.svc.Get(f.ctx, admin, c.ID)
	if got.State != StateFailed {
		t.Fatalf("%+v", got)
	}

	// A capture whose job never finished is failed by the sweep, and an expired one is deleted with its file.
	c3, err := f.svc.Start(f.ctx, admin, lnx, StartInput{InterfaceID: "eth0", DurationSeconds: 60, MaxBytes: agentproto.CaptureMinBytes})
	if err != nil {
		t.Fatal(err)
	}
	if err := f.svc.Sweep(f.ctx); err != nil {
		t.Fatal(err)
	}
	if g, _ := f.svc.Get(f.ctx, admin, c3.ID); g.State != StateRunning {
		t.Fatalf("a fresh capture was swept: %+v", g)
	}
	f.now = f.now.Add(3 * time.Hour)
	if err := f.svc.Sweep(f.ctx); err != nil {
		t.Fatal(err)
	}
	if g, _ := f.svc.Get(f.ctx, admin, c3.ID); g.State != StateFailed {
		t.Fatalf("a stuck capture was not failed: %+v", g)
	}
	// The failed ones are removed a day later.
	f.now = f.now.Add(48 * time.Hour)
	if err := f.svc.Sweep(f.ctx); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM packet_captures`) != 0 {
		t.Fatal("expired captures were not removed")
	}
	if f.auditCount(AuditExpire) != 2 {
		t.Fatalf("expiry audit records: %d", f.auditCount(AuditExpire))
	}
}

func TestInterfacesAndJobResults(t *testing.T) {
	f := newFixture(t)
	admin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	if l, err := f.svc.Interfaces(f.ctx, admin, lnx); err != nil || l != nil {
		t.Fatalf("%v %v", l, err)
	}
	if _, err := f.svc.RefreshInterfaces(f.ctx, admin, lnx); err != nil {
		t.Fatal(err)
	}
	line := agentproto.NativeResult(1, agentproto.CaptureInterfacesResult{Tool: "tcpdump", Present: true,
		Interfaces: []agentproto.CaptureInterface{{ID: "eth0", Name: "eth0", Up: true}}}, "", "")
	rec := func(payload map[string]string, stdout string) error {
		pj, _ := json.Marshal(payload)
		return f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
			return f.svc.record(f.ctx, tx, jobs.NativeResult{Device: lnx, Payload: pj, Stdout: stdout})
		})
	}
	if err := rec(map[string]string{"action": "interfaces"}, line); err != nil {
		t.Fatal(err)
	}
	l, _ := f.svc.Interfaces(f.ctx, admin, lnx)
	if l == nil || l.Tool != "tcpdump" || len(l.Interfaces) != 1 || l.Interfaces[0].ID != "eth0" {
		t.Fatalf("%+v", l)
	}
	for _, bad := range []string{"garbage", agentproto.NativeResult(1, nil, "x", "tcpdump is missing"),
		agentproto.NativeResult(1, agentproto.CaptureInterfacesResult{Tool: "evil"}, "", "")} {
		var refused jobs.RefusedResult
		if err := rec(map[string]string{"action": "interfaces"}, bad); !errors.As(err, &refused) {
			t.Fatalf("a bad interface answer was accepted: %v", err)
		}
	}
	// A capture that failed in the agent fails its row, even before the agent's own done call.
	c, err := f.svc.Start(f.ctx, admin, lnx, StartInput{InterfaceID: "eth0", DurationSeconds: 60, MaxBytes: agentproto.CaptureMinBytes})
	if err != nil {
		t.Fatal(err)
	}
	fail := agentproto.NativeResult(1, nil, "capture", "tcpdump stopped: eth0: No such device")
	if err := rec(map[string]string{"action": "run", "captureId": c.ID.String()}, fail); err != nil {
		t.Fatal(err)
	}
	g, _ := f.svc.Get(f.ctx, admin, c.ID)
	if g.State != StateFailed || g.Error == "" {
		t.Fatalf("%+v", g)
	}
}

func TestAgentReportsFailure(t *testing.T) {
	f := newFixture(t)
	admin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	c, err := f.svc.Start(f.ctx, admin, lnx, StartInput{InterfaceID: "eth0", DurationSeconds: 60, MaxBytes: agentproto.CaptureMinBytes})
	if err != nil {
		t.Fatal(err)
	}
	if err := f.svc.AgentDone(f.ctx, lnx, c.ID, agentproto.CaptureDone{Error: "tcpdump did not start"}); err != nil {
		t.Fatal(err)
	}
	g, _ := f.svc.Get(f.ctx, admin, c.ID)
	if g.State != StateFailed || g.Error != "tcpdump did not start" {
		t.Fatalf("%+v", g)
	}
	// A computer can capture again once the last capture ended.
	if _, err := f.svc.Start(f.ctx, admin, lnx, StartInput{InterfaceID: "eth0", DurationSeconds: 60, MaxBytes: agentproto.CaptureMinBytes}); err != nil {
		t.Fatal(err)
	}
}
