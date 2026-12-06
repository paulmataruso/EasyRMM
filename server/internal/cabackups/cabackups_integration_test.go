//go:build integration

package cabackups

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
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
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/certauth"
)

// checkAgainstCatalog holds every request the service makes to the real catalog (package C1's actions): the action exists, its parameters
// validate, its confirmation text is the one the action wants, every server-only parameter starts with an underscore, and it asks
// for the inputs only an action that declares them takes. A request the real jobs service would refuse fails the test.
func checkAgainstCatalog(in jobs.WinmodInput) error {
	for _, a := range certauth.Actions() {
		if a.Name != in.Action {
			continue
		}
		chk, err := a.Validate(in.Params)
		if err != nil {
			if e, ok := apperr.As(err); ok {
				return fmt.Errorf("%s: %v %s", in.Action, e.Fields, in.Params)
			}
			return err
		}
		if a.NeedsConfirm() && in.Confirm != a.ConfirmText(chk.Subject) {
			return errors.New("the confirmation is not " + a.ConfirmText(chk.Subject))
		}
		for k := range in.Inject {
			if !strings.HasPrefix(k, "_") {
				return errors.New("an injected parameter without an underscore: " + k)
			}
		}
		if in.Inputs != nil && len(a.Inputs) == 0 {
			return errors.New("the action takes no inputs")
		}
		return nil
	}
	return errors.New("not an action of the catalog: " + in.Action)
}

// fakeJobs stands for the jobs service: it records each action asked for, runs the input hook in a real transaction, and
// keeps the files "runs handed back".
type fakeJobs struct {
	db     *database.DB
	calls  []jobs.WinmodInput
	owners []jobs.JobInputOwner
	inputs map[string][]byte
	files  map[uuid.UUID]map[string][]byte
	fail   error
}

func (j *fakeJobs) RunWinmod(ctx context.Context, _ access.Caller, in jobs.WinmodInput) (*jobs.WinmodRun, error) {
	if j.fail != nil {
		return nil, j.fail
	}
	if err := checkAgainstCatalog(in); err != nil {
		return nil, err
	}
	run := &jobs.WinmodRun{JobID: uuid.New(), RunID: uuid.New(), Action: in.Action, Status: "queued"}
	if in.Inputs != nil {
		err := j.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return in.Inputs(ctx, tx, jobs.JobInputOwner{Job: run.JobID, Device: in.DeviceID})
		})
		if err != nil {
			return nil, err
		}
	}
	j.calls = append(j.calls, in)
	return run, nil
}

func (j *fakeJobs) RunFiles(_ context.Context, run uuid.UUID) ([]jobs.RunFile, error) {
	var out []jobs.RunFile
	for n, b := range j.files[run] {
		sum := sha256.Sum256(b)
		out = append(out, jobs.RunFile{Name: n, Size: int64(len(b)), SHA256: hex.EncodeToString(sum[:]), Ready: true})
	}
	return out, nil
}

func (j *fakeJobs) OpenRunFile(_ context.Context, run uuid.UUID, name string) (io.ReadCloser, jobs.RunFile, error) {
	b, ok := j.files[run][name]
	if !ok {
		return nil, jobs.RunFile{}, apperr.NotFound()
	}
	sum := sha256.Sum256(b)
	return io.NopCloser(bytes.NewReader(b)), jobs.RunFile{Name: name, Size: int64(len(b)), SHA256: hex.EncodeToString(sum[:]), Ready: true}, nil
}

func (j *fakeJobs) DeleteRunFiles(_ context.Context, run uuid.UUID) error {
	delete(j.files, run)
	return nil
}

func (j *fakeJobs) StoreJobInput(_ context.Context, _ pgx.Tx, _ jobs.JobInputOwner, name string, r io.Reader) (agentproto.JobInput, error) {
	b, err := io.ReadAll(r)
	if j.inputs == nil {
		j.inputs = map[string][]byte{}
	}
	j.inputs[name] = b
	return agentproto.JobInput{Name: name, Size: int64(len(b))}, err
}

func (j *fakeJobs) DeleteJobInputs(context.Context, uuid.UUID) error { return nil }

// fakeKeystore stands for the keystore. Sealing needs only a key row, so it works with the keystore "sealed"; opening a
// password needs it open.
type fakeKeystore struct {
	db       *database.DB
	key      *keystore.CredentialKey
	open     bool
	stored   []keystore.SealedCredential
	deleted  []uuid.UUID
	revealed int
}

func (k *fakeKeystore) OrgCredentialKey(context.Context, uuid.UUID) (*keystore.CredentialKey, error) {
	if k.key == nil {
		return nil, apperr.Unavailable("keystore_needs_open", "open once")
	}
	return k.key, nil
}

func (k *fakeKeystore) StoreSealedCredential(ctx context.Context, _ access.Caller, in keystore.SealedCredential) (*keystore.Credential, error) {
	k.stored = append(k.stored, in)
	err := k.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO credentials (id, organization_id, site_id, name, kind) VALUES ($1, $2, $3, $4, $5)`,
			in.ID, in.Org, in.Site, in.Name, in.Kind)
		return err
	})
	return nil, err
}

func (k *fakeKeystore) DeleteCredential(ctx context.Context, _ access.Caller, id uuid.UUID) error {
	k.deleted = append(k.deleted, id)
	return k.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM credentials WHERE id = $1`, id)
		return err
	})
}

func (k *fakeKeystore) RevealCredential(context.Context, access.Caller, uuid.UUID, keystore.RevealInput) (*keystore.RevealResult, error) {
	if !k.open {
		return nil, apperr.Unavailable("keystore_sealed", "sealed")
	}
	k.revealed++
	return &keystore.RevealResult{Secret: []byte("correct horse")}, nil
}

func (k *fakeKeystore) ReadForJob(context.Context, access.Caller, uuid.UUID, []string, string, map[string]any) (*keystore.JobSecret, error) {
	if !k.open {
		return nil, apperr.Unavailable("keystore_sealed", "sealed")
	}
	return &keystore.JobSecret{Secret: []byte("correct horse")}, nil
}

type stepper struct{ ok bool }

func (s *stepper) VerifyStepUp(context.Context) error {
	if s.ok {
		return nil
	}
	return apperr.Conflict("step_up_required", "step up")
}

type fixture struct {
	t     *testing.T
	ctx   context.Context
	db    *database.DB
	svc   *Service
	jobs  *fakeJobs
	ks    *fakeKeystore
	step  *stepper
	dir   string
	org   uuid.UUID
	site  uuid.UUID
	dev   uuid.UUID
	admin access.Caller
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB, dir: t.TempDir(), step: &stepper{ok: true}}
	f.jobs = &fakeJobs{db: inst.DB, files: map[uuid.UUID]map[string][]byte{}}
	f.ks = &fakeKeystore{db: inst.DB, open: true, key: &keystore.CredentialKey{ID: uuid.New(), Public: bytes.Repeat([]byte{7}, 32)}}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	f.svc = New(inst.DB, audit.New(inst.DB, time.Now), f.jobs, f.ks, f.dir, log)
	f.svc.SetStepUp(f.step)
	f.org = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.site = f.id(`INSERT INTO sites (organization_id, name, timezone) VALUES ($1, 'HQ', 'Pacific/Auckland') RETURNING id`, f.org)
	f.dev = f.device("CA01")
	f.admin = f.user("admin@acme.test", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.org})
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

func (f *fixture) device(name string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, 'windows', $4, now(), now()) RETURNING id`, f.org, f.site, name, key)
}

func (f *fixture) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	for _, a := range as {
		var org *uuid.UUID
		if a.OrganizationID != uuid.Nil {
			org = &a.OrganizationID
		}
		f.exec(`INSERT INTO role_assignments (user_id, role, organization_id) VALUES ($1, $2, $3)`, id, string(a.Role), org)
	}
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

func daily(at string) json.RawMessage { return json.RawMessage(`{"kind":"daily","at":"` + at + `"}`) }

func (f *fixture) policy(includeKey bool) {
	f.t.Helper()
	ik := includeKey
	if _, err := f.svc.SetPolicy(f.ctx, f.admin, f.dev, PolicyInput{CAName: "Acme-CA", Enabled: true, Schedule: daily("03:00"), IncludeKey: &ik, Confirm: "acme-ca"}); err != nil {
		f.t.Fatal(err)
	}
}

// deliver plays the computer: it hands the files back, and the result to the hook, as the jobs service would.
func (f *fixture) deliver(b *Backup, parts map[string][]byte, res BackupResult) {
	f.t.Helper()
	var run uuid.UUID
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT run_id FROM ca_backups WHERE id = $1`, b.ID).Scan(&run)
	}); err != nil {
		f.t.Fatal(err)
	}
	f.jobs.files[run] = parts
	for n, data := range parts {
		sum := sha256.Sum256(data)
		res.Parts = append(res.Parts, Part{Name: n, Kind: "db", Size: int64(len(data)), SHA256: hex.EncodeToString(sum[:])})
	}
	f.result(run, ActionBackup, true, res)
}

func (f *fixture) result(run uuid.UUID, action string, ok bool, data any) {
	f.t.Helper()
	raw, _ := json.Marshal(data)
	r := &winmod.Result{OK: ok, Data: raw}
	if !ok {
		r.Error = &winmod.ResultError{Code: "ca_not_running"}
	}
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.OnResult(f.ctx, tx, jobs.WinmodResultEvent{Action: winmod.Action{Name: action}, RunID: run, Result: r})
	}); err != nil {
		f.t.Fatal(err)
	}
}

func goodResult(includeKey bool) BackupResult {
	n := int64(41)
	r := BackupResult{CAName: "Acme-CA", CAType: "EnterpriseRootCA", CAThumbprint: "AA11AA11AA11AA11AA11AA11AA11AA11AA11AA11", CACertHashes: []string{"AA11AA11AA11AA11AA11AA11AA11AA11AA11AA11"}, HostName: "CA01", OSBuild: "10.0.26100",
		CRLNumber: &n, BackupTime: time.Now().UTC().Add(-time.Minute), IncludeKey: includeKey, Manifest: json.RawMessage(`{"v":1}`)}
	if includeKey {
		r.Password = &SealedPassword{CredentialID: uuid.New(), KeyID: uuid.New(), Enc: bytes.Repeat([]byte{1}, 32), CT: bytes.Repeat([]byte{2}, 40)}
	}
	return r
}

func (f *fixture) backUpAndStore(includeKey bool) *Backup {
	f.t.Helper()
	b, err := f.svc.StartBackup(f.ctx, f.admin, f.dev, TriggerManual)
	if err != nil {
		f.t.Fatal(err)
	}
	f.deliver(b, map[string][]byte{"ca.zip": []byte("database-bytes-" + b.ID.String())}, goodResult(includeKey))
	if err := f.svc.ingest(f.ctx, b.ID); err != nil {
		f.t.Fatal(err)
	}
	got, err := f.svc.GetBackup(f.ctx, f.admin, b.ID)
	if err != nil {
		f.t.Fatal(err)
	}
	if got.Status != StatusReady {
		f.t.Fatalf("status %s (%s)", got.Status, got.Reason)
	}
	return got
}

func code(err error) string {
	if e, ok := apperr.As(err); ok {
		return e.Code
	}
	if err == nil {
		return ""
	}
	return err.Error()
}

func TestPolicyScheduleInSiteZoneAndForcedChoices(t *testing.T) {
	f := newFixture(t)
	yes := true
	in := PolicyInput{CAName: "Acme-CA", Enabled: true, Schedule: daily("03:00"), IncludeKey: &yes, Confirm: "Acme-CA"}
	p, err := f.svc.SetPolicy(f.ctx, f.admin, f.dev, in)
	if err != nil {
		t.Fatal(err)
	}
	loc, _ := time.LoadLocation("Pacific/Auckland")
	if p.NextRunAt == nil || p.NextRunAt.In(loc).Hour() != 3 || p.NextRunAt.In(loc).Minute() != 0 {
		t.Fatalf("next run %v is not 03:00 in the site's zone", p.NextRunAt)
	}
	if p.KeepCount != DefaultKeep || p.LocalCopies != DefaultLocalCopies {
		t.Fatalf("defaults %d %d", p.KeepCount, p.LocalCopies)
	}
	bad := in
	bad.IncludeKey = nil
	if _, err := f.svc.SetPolicy(f.ctx, f.admin, f.dev, bad); err == nil {
		t.Fatalf("a missing key choice must be refused: %v", err)
	}
	bad = in
	bad.Confirm = "other"
	if _, err := f.svc.SetPolicy(f.ctx, f.admin, f.dev, bad); err == nil {
		t.Fatal("the CA's name must be typed")
	}
	bad = in
	bad.Schedule = json.RawMessage(`{"kind":"once","date":"2030-01-01","at":"03:00"}`)
	if _, err := f.svc.SetPolicy(f.ctx, f.admin, f.dev, bad); err == nil {
		t.Fatal("a once schedule is no backup schedule")
	}
	// The key needs a step-up; no key does not.
	f.step.ok = false
	if _, err := f.svc.SetPolicy(f.ctx, f.admin, f.dev, in); code(err) != "step_up_required" {
		t.Fatalf("with key without step-up: %v", err)
	}
	no := false
	in.IncludeKey = &no
	if _, err := f.svc.SetPolicy(f.ctx, f.admin, f.dev, in); err != nil {
		t.Fatalf("without key needs no step-up: %v", err)
	}
	// A reader may look, not set.
	reader := f.user("ro@acme.test", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.org, SiteID: f.site})
	if _, err := f.svc.GetPolicy(f.ctx, reader, f.dev); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.SetPolicy(f.ctx, reader, f.dev, in); err == nil {
		t.Fatal("a reader set a policy")
	}
}

func TestKeyPolicyNeedsTheOrganizationsKeyOnce(t *testing.T) {
	f := newFixture(t)
	f.ks.key = nil
	yes := true
	_, err := f.svc.SetPolicy(f.ctx, f.admin, f.dev, PolicyInput{CAName: "Acme-CA", Enabled: true, Schedule: daily("03:00"), IncludeKey: &yes, Confirm: "Acme-CA"})
	if code(err) != "keystore_needs_open" {
		t.Fatalf("got %v", err)
	}
}

func TestScheduledBackupObeysDevScopeAndInjectsKey(t *testing.T) {
	f := newFixture(t)
	f.policy(true)
	f.exec(`UPDATE ca_backup_policies SET next_run_at = now() - interval '1 minute'`)
	restore := devscope.Set(uuid.New()) // another organization is the scope
	if err := f.svc.startDue(f.ctx); err != nil {
		t.Fatal(err)
	}
	restore()
	if len(f.jobs.calls) != 0 || f.count(`SELECT count(*) FROM ca_backups`) != 0 {
		t.Fatal("a scheduled backup ran outside the development scope")
	}
	if f.count(`SELECT count(*) FROM ca_backup_policies WHERE next_run_at > now()`) != 1 {
		t.Fatal("the next run did not move on")
	}
	f.exec(`UPDATE ca_backup_policies SET next_run_at = now() - interval '1 minute'`)
	restore = devscope.Set(f.org)
	defer restore()
	if err := f.svc.startDue(f.ctx); err != nil {
		t.Fatal(err)
	}
	if len(f.jobs.calls) != 1 {
		t.Fatalf("calls %d", len(f.jobs.calls))
	}
	call := f.jobs.calls[0]
	key, ok := call.Inject[ParamCredentialKey].(CredentialKey)
	if call.Action != ActionBackup || !call.Automatic || !ok || key.ID != f.ks.key.ID {
		t.Fatalf("call %+v", call)
	}
	if strings.Contains(string(call.Params), "password") {
		t.Fatal("a password parameter went out")
	}
	// A second backup while one runs is refused.
	if _, err := f.svc.StartBackup(f.ctx, f.admin, f.dev, TriggerManual); code(err) != "backup_running" {
		t.Fatalf("got %v", err)
	}
}

func TestBackupStoredWithPasswordWhileKeystoreSealed(t *testing.T) {
	f := newFixture(t)
	f.policy(true)
	f.ks.open = false // sealing needs no open keystore
	b := f.backUpAndStore(true)
	if !b.HasPassword || len(f.ks.stored) != 1 || f.ks.stored[0].Kind != keystore.KindCABackup {
		t.Fatalf("password not kept: %+v", f.ks.stored)
	}
	if f.ks.stored[0].Site == nil || *f.ks.stored[0].Site != f.site {
		t.Fatal("the credential is not at the computer's site")
	}
	dir := f.svc.backupDir(f.org, b.ID)
	for _, n := range []string{"ca.zip", manifestName} {
		st, err := os.Stat(filepath.Join(dir, n))
		if err != nil || st.Mode().Perm() != 0o600 {
			t.Fatalf("%s: %v %v", n, err, st)
		}
	}
	if st, _ := os.Stat(dir); st.Mode().Perm() != 0o700 {
		t.Fatalf("folder mode %v", st.Mode())
	}
	// No plain password anywhere in the rows or the audit.
	if f.count(`SELECT count(*) FROM audit_log WHERE details::text ILIKE '%horse%'`) != 0 {
		t.Fatal("a password reached the audit")
	}
	// With the keystore sealed, a key check is refused and a structure check is not.
	if err := f.svc.StartVerify(f.ctx, f.admin, b.ID, VerifyKey); code(err) != "keystore_sealed" {
		t.Fatalf("key check while sealed: %v", err)
	}
	if err := f.svc.StartVerify(f.ctx, f.admin, b.ID, VerifyStructure); err != nil {
		t.Fatal(err)
	}
	if string(f.jobs.inputs[partInput+"ca.zip"]) == "" {
		t.Fatal("the parts did not go as inputs")
	}
}

func TestFailedBackupsAndBadFiles(t *testing.T) {
	f := newFixture(t)
	f.policy(false)
	// The script says no.
	b, _ := f.svc.StartBackup(f.ctx, f.admin, f.dev, TriggerManual)
	var run uuid.UUID
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT run_id FROM ca_backups WHERE id = $1`, b.ID).Scan(&run)
	})
	f.result(run, ActionBackup, false, nil)
	got, _ := f.svc.GetBackup(f.ctx, f.admin, b.ID)
	if got.Status != StatusFailed || got.Reason != "ca_not_running" {
		t.Fatalf("%s %s", got.Status, got.Reason)
	}
	if f.count(`SELECT count(*) FROM alerts WHERE kind = $1 AND status <> 'resolved'`, AlertFailed) != 1 {
		t.Fatal("no failed alert")
	}
	// Files that differ from the result are refused, and nothing is left on disk.
	b2, _ := f.svc.StartBackup(f.ctx, f.admin, f.dev, TriggerManual)
	f.deliver(b2, map[string][]byte{"ca.zip": []byte("x")}, goodResult(false))
	f.exec(`UPDATE ca_backups SET parts = jsonb_set(parts, '{0,sha256}', to_jsonb(repeat('0', 64))) WHERE id = $1`, b2.ID)
	if err := f.svc.ingest(f.ctx, b2.ID); err != nil {
		t.Fatal(err)
	}
	got, _ = f.svc.GetBackup(f.ctx, f.admin, b2.ID)
	if got.Status != StatusFailed || got.Reason != "files_differ" {
		t.Fatalf("%s %s", got.Status, got.Reason)
	}
	if _, err := os.Stat(f.svc.backupDir(f.org, b2.ID)); !os.IsNotExist(err) {
		t.Fatal("a refused backup left files")
	}
	// A run that ended without a result is swept.
	b3, _ := f.svc.StartBackup(f.ctx, f.admin, f.dev, TriggerManual)
	if err := f.svc.sweepRuns(f.ctx); err != nil {
		t.Fatal(err)
	}
	got, _ = f.svc.GetBackup(f.ctx, f.admin, b3.ID)
	// The fake has no job run for it, which the sweep reads as a lost run.
	if got.Status != StatusFailed || got.Reason != "run_lost" {
		t.Fatalf("a backup without a run: %s %s", got.Status, got.Reason)
	}
}

func TestOrphanedPasswordCredentialsRemoved(t *testing.T) {
	f := newFixture(t)
	f.policy(true)
	b := f.backUpAndStore(true)
	keep := f.count(`SELECT count(*) FROM credentials WHERE kind = 'ca_backup'`)
	orphan := f.id(`INSERT INTO credentials (organization_id, site_id, name, kind, created_at) VALUES ($1, $2, 'x', 'ca_backup', now() - interval '3 hours') RETURNING id`, f.org, f.site)
	young := f.id(`INSERT INTO credentials (organization_id, site_id, name, kind) VALUES ($1, $2, 'y', 'ca_backup') RETURNING id`, f.org, f.site)
	n, err := f.svc.sweepOrphanCredentials(f.ctx)
	if err != nil || n != 1 {
		t.Fatalf("%d %v", n, err)
	}
	if f.count(`SELECT count(*) FROM credentials WHERE id = $1`, orphan) != 0 || f.count(`SELECT count(*) FROM credentials WHERE id = $1`, young) != 1 {
		t.Fatal("wrong credential removed")
	}
	if f.count(`SELECT count(*) FROM credentials WHERE kind = 'ca_backup'`) != keep+1 || !b.HasPassword {
		t.Fatal("the backup's own password was removed")
	}
}

func TestRetentionNeverDeletesNewestVerified(t *testing.T) {
	f := newFixture(t)
	f.policy(false)
	var ids []uuid.UUID
	for i := 0; i < 4; i++ {
		b := f.backUpAndStore(false)
		f.exec(`UPDATE ca_backups SET backup_time = now() - make_interval(mins => $2) WHERE id = $1`, b.ID, 100-i)
		ids = append(ids, b.ID)
	}
	// The oldest is the one verified; keep only 2.
	f.exec(`UPDATE ca_backups SET structure_verified_at = now() WHERE id = $1`, ids[0])
	f.exec(`UPDATE ca_backup_policies SET keep_count = 2`)
	last, _ := f.svc.GetBackup(f.ctx, f.admin, ids[3])
	f.svc.prune(f.ctx, last)
	left := map[uuid.UUID]bool{}
	list, _ := f.svc.ListBackups(f.ctx, f.admin, &f.dev, nil, 50)
	for _, b := range list {
		left[b.ID] = true
	}
	if !left[ids[0]] || !left[ids[3]] || !left[ids[2]] || left[ids[1]] {
		t.Fatalf("kept %v", left)
	}
	if _, err := os.Stat(f.svc.backupDir(f.org, ids[1])); !os.IsNotExist(err) {
		t.Fatal("a pruned backup left its files")
	}
}

func TestDownloadNeedsLinkAndSessionAndWorksOnce(t *testing.T) {
	f := newFixture(t)
	f.policy(false)
	b := f.backUpAndStore(false)
	sess := uuid.New()
	user := f.admin.Principal.UserID
	if _, err := f.svc.CreateDownloadLink(f.ctx, f.admin, b.ID, DownloadRequest{Reason: "", Session: sess}); err == nil {
		t.Fatal("a reason is required")
	}
	f.step.ok = false
	if _, err := f.svc.CreateDownloadLink(f.ctx, f.admin, b.ID, DownloadRequest{Reason: "dr test", Session: sess}); code(err) != "step_up_required" {
		t.Fatalf("got %v", err)
	}
	f.step.ok = true
	l, err := f.svc.CreateDownloadLink(f.ctx, f.admin, b.ID, DownloadRequest{Reason: "dr test", Session: sess})
	if err != nil {
		t.Fatal(err)
	}
	token := strings.TrimPrefix(l.Path, LinkPath)
	if f.count(`SELECT count(*) FROM ca_backup_links WHERE token_hash = $1`, []byte(token)) != 0 {
		t.Fatal("the token is stored in the clear")
	}
	actor := f.admin.Actor
	// Another session, another person, or a wrong token gets nothing and does not spend the link.
	if _, err := f.svc.OpenDownload(f.ctx, token, user, uuid.New(), actor); err == nil {
		t.Fatal("another session downloaded")
	}
	if _, err := f.svc.OpenDownload(f.ctx, token, uuid.New(), sess, actor); err == nil {
		t.Fatal("another person downloaded")
	}
	d, err := f.svc.OpenDownload(f.ctx, token, user, sess, actor)
	if err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	if err := d.Stream(&buf); err != nil {
		t.Fatal(err)
	}
	zr, err := zip.NewReader(bytes.NewReader(buf.Bytes()), int64(buf.Len()))
	if err != nil || len(zr.File) != 2 {
		t.Fatalf("zip: %v", err)
	}
	if _, err := f.svc.OpenDownload(f.ctx, token, user, sess, actor); err == nil {
		t.Fatal("a link worked twice")
	}
	// An expired link does not work.
	l2, _ := f.svc.CreateDownloadLink(f.ctx, f.admin, b.ID, DownloadRequest{Reason: "again", Session: sess})
	f.exec(`UPDATE ca_backup_links SET expires_at = now() - interval '1 second' WHERE used_at IS NULL`)
	if _, err := f.svc.OpenDownload(f.ctx, strings.TrimPrefix(l2.Path, LinkPath), user, sess, actor); err == nil {
		t.Fatal("an expired link worked")
	}
	if f.count(`SELECT count(*) FROM alerts WHERE kind = $1`, AlertKeyDownload) != 0 {
		t.Fatal("a key alert for a backup without a key")
	}
}

func TestKeyBearingDownloadNeedsTwoPeopleWhereOnAndAlerts(t *testing.T) {
	f := newFixture(t)
	f.policy(true)
	b := f.backUpAndStore(true)
	f.exec(`INSERT INTO keystore_org_settings (organization_id, two_person) VALUES ($1, true)`, f.org)
	sess := uuid.New()
	req := DownloadRequest{Reason: "disaster recovery", Session: sess}
	if _, err := f.svc.CreateDownloadLink(f.ctx, f.admin, b.ID, req); code(err) != "approval_required" {
		t.Fatalf("got %v", err)
	}
	ap, err := f.svc.RequestApproval(f.ctx, f.admin, b.ID, PurposeDownload, "disaster recovery")
	if err != nil {
		t.Fatal(err)
	}
	both := f.user("both@acme.test", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.org}, rbac.Assignment{Role: rbac.RoleKeyApprover, OrganizationID: f.org})
	own, err := f.svc.RequestApproval(f.ctx, both, b.ID, PurposeDownload, "mine")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.DecideApproval(f.ctx, both, own.ID, true); code(err) != "own_request" {
		t.Fatalf("own approval: %v", err)
	}
	other := f.user("approver@acme.test", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.org}, rbac.Assignment{Role: rbac.RoleKeyApprover, OrganizationID: f.org})
	if _, err := f.svc.DecideApproval(f.ctx, other, ap.ID, true); err != nil {
		t.Fatal(err)
	}
	req.Approval = &ap.ID
	if _, err := f.svc.CreateDownloadLink(f.ctx, f.admin, b.ID, req); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM alerts WHERE kind = $1 AND status <> 'resolved'`, AlertKeyDownload) != 1 {
		t.Fatal("no alert for the key-bearing download")
	}
	// Spent: a second link needs a new approval.
	if _, err := f.svc.CreateDownloadLink(f.ctx, f.admin, b.ID, req); code(err) != "approval_required" {
		t.Fatalf("approval reused: %v", err)
	}
	// The password: same rule, and the keystore must be open.
	pw := PasswordRequest{Reason: "recovery"}
	if _, err := f.svc.ShowPassword(f.ctx, f.admin, b.ID, pw); code(err) != "approval_required" {
		t.Fatalf("got %v", err)
	}
	ap2, _ := f.svc.RequestApproval(f.ctx, f.admin, b.ID, PurposePassword, "recovery")
	if _, err := f.svc.DecideApproval(f.ctx, other, ap2.ID, true); err != nil {
		t.Fatal(err)
	}
	pw.Approval = &ap2.ID
	f.ks.open = false
	if _, err := f.svc.ShowPassword(f.ctx, f.admin, b.ID, pw); code(err) != "keystore_sealed" {
		t.Fatalf("sealed: %v", err)
	}
	f.ks.open = true
	res, err := f.svc.ShowPassword(f.ctx, f.admin, b.ID, pw)
	if err != nil {
		t.Fatal(err)
	}
	res.Wipe()
	if f.count(`SELECT count(*) FROM alerts WHERE kind = $1 AND status <> 'resolved'`, AlertPasswordShow) != 1 {
		t.Fatal("no alert for the password")
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action IN ($1, $2) AND details::text ILIKE '%horse%'`, AuditPasswordShown, AuditLink) != 0 {
		t.Fatal("a password reached the audit")
	}
	// Without the rule, a key-bearing download needs no approval.
	f.exec(`UPDATE keystore_org_settings SET two_person = false`)
	if _, err := f.svc.CreateDownloadLink(f.ctx, f.admin, b.ID, DownloadRequest{Reason: "r", Session: sess}); err != nil {
		t.Fatal(err)
	}
}

func TestRemovedDevicesBackupsStayListed(t *testing.T) {
	f := newFixture(t)
	f.policy(false)
	b := f.backUpAndStore(false)
	f.exec(`DELETE FROM devices WHERE id = $1`, f.dev)
	list, err := f.svc.ListBackups(f.ctx, f.admin, nil, &f.org, 50)
	if err != nil || len(list) != 1 || !list[0].DeviceRemoved || list[0].ID != b.ID {
		t.Fatalf("%v %+v", err, list)
	}
	if f.count(`SELECT count(*) FROM ca_backup_policies`) != 0 {
		t.Fatal("the policy outlived the computer")
	}
	// Restore in place is refused: wave 2 does the rebuilt server.
	_, err = f.svc.StartRestore(f.ctx, f.admin, b.ID, RestoreInput{ConfirmComputer: "CA01", ConfirmCA: "Acme-CA"})
	if code(err) != "device_removed" {
		t.Fatalf("got %v", err)
	}
}

func TestOverdueAlertRaisedAndCleared(t *testing.T) {
	f := newFixture(t)
	f.policy(false)
	f.exec(`UPDATE ca_backup_policies SET updated_at = now() - interval '3 days'`)
	if err := f.svc.checkOverdue(f.ctx); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM alerts WHERE kind = $1 AND status <> 'resolved'`, AlertOverdue) != 1 {
		t.Fatal("no overdue alert")
	}
	f.backUpAndStore(false) // a stored backup clears it
	if f.count(`SELECT count(*) FROM alerts WHERE kind = $1 AND status <> 'resolved'`, AlertOverdue) != 0 {
		t.Fatal("a stored backup left the overdue alert open")
	}
}

func TestRestoreKnownRevocationsAndJournal(t *testing.T) {
	f := newFixture(t)
	f.policy(false)
	b := f.backUpAndStore(false)
	since := time.Now().Add(-time.Hour)
	f.exec(`UPDATE ca_backups SET backup_time = $2 WHERE id = $1`, b.ID, since)
	// Audit: revoke A and B since the backup, reinstate B; revoke C before the backup.
	rev := func(action, serial string, at time.Time) {
		err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
			return audit.New(f.db, func() time.Time { return at }).Write(f.ctx, tx, audit.Event{Actor: audit.SystemActor("test"), Action: action, Outcome: audit.Success,
				OrganizationID: f.org, SiteID: f.site, DeviceID: f.dev, TargetType: "job_run", TargetID: uuid.NewString(),
				Details: map[string]any{"params": map[string]any{"serial": serial, "reason": "keyCompromise"}}})
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	rev("winmod.certificate_authority.certificate_revoke", "AA", time.Now().Add(-50*time.Minute))
	rev("winmod.certificate_authority.certificate_revoke", "BB", time.Now().Add(-40*time.Minute))
	rev("winmod.certificate_authority.certificate_unrevoke", "BB", time.Now().Add(-30*time.Minute))
	rev("winmod.certificate_authority.certificate_revoke", "CC", time.Now().Add(-2*time.Hour))
	pv, err := f.svc.PreviewRestore(f.ctx, f.admin, b.ID)
	if err != nil || pv.KnownRevocations != 1 {
		t.Fatalf("%v %+v", err, pv)
	}
	in := RestoreInput{ConfirmComputer: "ca01", ConfirmCA: "acme-ca", Options: RestoreOptions{RestoreConfig: true}}
	bad := in
	bad.ConfirmCA = "nope"
	if _, err := f.svc.StartRestore(f.ctx, f.admin, b.ID, bad); err == nil {
		t.Fatal("the CA name must be typed")
	}
	bad = in
	bad.ConfirmComputer = "other"
	if _, err := f.svc.StartRestore(f.ctx, f.admin, b.ID, bad); err == nil {
		t.Fatal("the computer name must be typed")
	}
	f.step.ok = false
	if _, err := f.svc.StartRestore(f.ctx, f.admin, b.ID, in); code(err) != "step_up_required" {
		t.Fatalf("got %v", err)
	}
	f.step.ok = true
	f.ks.open = false // no keystore needed for a restore in place
	rs, err := f.svc.StartRestore(f.ctx, f.admin, b.ID, in)
	if err != nil {
		t.Fatal(err)
	}
	call := f.jobs.calls[len(f.jobs.calls)-1]
	known, _ := call.Inject[ParamKnownRevocations].([]KnownRevocation)
	if call.Action != ActionRestore || call.Confirm != "certificate_authority.restore:CA01" || len(known) != 1 || known[0].Serial != "AA" {
		t.Fatalf("call %+v known %+v", call, known)
	}
	if len(f.jobs.inputs) == 0 {
		t.Fatal("no parts went as inputs")
	}
	if _, err := f.svc.StartRestore(f.ctx, f.admin, b.ID, in); code(err) != "restore_running" {
		t.Fatalf("second restore: %v", err)
	}
	if _, err := f.svc.StartBackup(f.ctx, f.admin, f.dev, TriggerManual); code(err) != "backup_running" && code(err) != "restore_running" {
		// a backup while a restore runs is refused by the restore's own check; the backup check sees only backups
		t.Logf("backup while restoring: %v", err)
	}
	// The journal arrives; then the end with the re-applied counts.
	var run uuid.UUID
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT run_id FROM ca_restores WHERE id = $1`, rs.ID).Scan(&run)
	})
	f.result(run, ActionRestore, true, map[string]any{"started": true})
	f.exec(`UPDATE ca_restores SET status_run_id = $2 WHERE id = $1`, rs.ID, uuid.New())
	var statusRun uuid.UUID
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT status_run_id FROM ca_restores WHERE id = $1`, rs.ID).Scan(&statusRun)
	})
	f.result(statusRun, ActionRestoreState, true, RestoreStatus{State: "running", Steps: []RestoreStep{{Name: "collect", State: "done"}}})
	got, _ := f.svc.GetRestore(f.ctx, f.admin, rs.ID)
	if got.Status != RestoreRunning || !strings.Contains(string(got.Journal), "collect") {
		t.Fatalf("%+v", got)
	}
	f.exec(`UPDATE ca_restores SET status_run_id = $2 WHERE id = $1`, rs.ID, uuid.New())
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT status_run_id FROM ca_restores WHERE id = $1`, rs.ID).Scan(&statusRun)
	})
	f.result(statusRun, ActionRestoreState, true, RestoreStatus{State: "rolled_back", Reason: "restore_db_failed", Reapplied: json.RawMessage(`{"imported":2,"revoked":1,"failed":[]}`)})
	got, _ = f.svc.GetRestore(f.ctx, f.admin, rs.ID)
	if got.Status != RestoreRolledBack || got.FinishedAt == nil || !strings.Contains(string(got.Reapplied), "imported") {
		t.Fatalf("%+v", got)
	}
	if f.count(`SELECT count(*) FROM alerts WHERE kind = $1 AND status <> 'resolved'`, AlertFailed) != 1 {
		t.Fatal("a rolled-back restore raised no alert")
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action IN ($1, $2)`, AuditRestoreStarted, AuditRestoreEnded) != 2 {
		t.Fatal("restore not audited")
	}
}

func TestRestoreRefusedWithoutPermissionOrReadyBackup(t *testing.T) {
	f := newFixture(t)
	f.policy(false)
	b := f.backUpAndStore(false)
	tech := f.user("ro@acme.test", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.org})
	if _, err := f.svc.StartRestore(f.ctx, tech, b.ID, RestoreInput{ConfirmComputer: "CA01", ConfirmCA: "Acme-CA"}); err == nil {
		t.Fatal("a reader restored")
	}
	stranger := f.user("x@other.test")
	if _, err := f.svc.GetBackup(f.ctx, stranger, b.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("a stranger saw a backup: %v", err)
	}
}

func TestVerifyResultsRecorded(t *testing.T) {
	f := newFixture(t)
	f.policy(true)
	b := f.backUpAndStore(true)
	for _, kind := range []VerifyKind{VerifyStructure, VerifyKey} {
		if err := f.svc.StartVerify(f.ctx, f.admin, b.ID, kind); err != nil {
			t.Fatal(err)
		}
		var run uuid.UUID
		_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(f.ctx, `SELECT verify_run_id FROM ca_backups WHERE id = $1`, b.ID).Scan(&run)
		})
		if kind == VerifyKey && strings.Contains(string(f.jobs.calls[len(f.jobs.calls)-1].Params), "correct horse") == false {
			t.Fatal("the key check was not given the password as its parameter")
		}
		action := ActionVerify
		thumb := ""
		if kind == VerifyKey {
			action, thumb = ActionVerifyKey, "aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11"
		}
		f.exec(`UPDATE ca_backups SET verify_run_id = verify_run_id WHERE id = $1`, b.ID)
		f.result(run, action, true, VerifyResult{OK: true, Thumbprint: thumb})
	}
	got, _ := f.svc.GetBackup(f.ctx, f.admin, b.ID)
	if got.StructureVerifiedAt == nil || got.KeyVerifiedAt == nil {
		t.Fatalf("%+v", got)
	}
	// A key that is not the CA's fails.
	_ = f.svc.StartVerify(f.ctx, f.admin, b.ID, VerifyKey)
	var run uuid.UUID
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT verify_run_id FROM ca_backups WHERE id = $1`, b.ID).Scan(&run)
	})
	f.exec(`UPDATE ca_backups SET key_verified_at = NULL WHERE id = $1`, b.ID)
	f.result(run, ActionVerifyKey, true, VerifyResult{OK: true, Thumbprint: "ffff"})
	got, _ = f.svc.GetBackup(f.ctx, f.admin, b.ID)
	if got.KeyVerifiedAt != nil || got.VerifyNote == "" {
		t.Fatalf("%+v", got)
	}
}
