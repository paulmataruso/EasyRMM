//go:build integration

package linuxssh

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

const secretMarker = "FAKE-PRIVATE-KEY-MARKER-0123456789"

// fakeKS stores sealed credentials as plain credential rows and answers reads with a marker secret.
type fakeKS struct {
	f     *fx
	reads []string
	audit *audit.Logger
}

func (k *fakeKS) OrgCredentialKey(context.Context, uuid.UUID) (*keystore.CredentialKey, error) {
	return &keystore.CredentialKey{ID: uuid.New(), Public: make([]byte, 32)}, nil
}

func (k *fakeKS) StoreSealedCredential(ctx context.Context, _ access.Caller, in keystore.SealedCredential) (*keystore.Credential, error) {
	k.f.exec(`INSERT INTO credentials (id, organization_id, site_id, name, kind, secret_set_at) VALUES ($1, $2, $3, $4, $5, now())`,
		in.ID, in.Org, in.Site, in.Name, in.Kind)
	return &keystore.Credential{ID: in.ID}, nil
}

func (k *fakeKS) ReadForJobTx(ctx context.Context, tx pgx.Tx, c access.Caller, id uuid.UUID, kinds []string, purpose string, _ map[string]any) (*keystore.JobSecret, error) {
	k.reads = append(k.reads, purpose+":"+kinds[0]+":"+id.String())
	if k.audit != nil {
		// Like the keystore's: the reveal is recorded in the caller's transaction.
		if err := k.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: keystore.ActionCredentialReveal, Outcome: audit.Success,
			TargetType: "credential", TargetID: id.String(), Details: map[string]any{"purpose": purpose}}); err != nil {
			return nil, err
		}
	}
	return &keystore.JobSecret{Secret: []byte(secretMarker)}, nil
}

type stepper struct{ ok bool }

func (s *stepper) VerifyStepUp(context.Context) error {
	if s.ok {
		return nil
	}
	return apperr.Conflict("step_up_required", "step up")
}

type allow struct{}

func (allow) Allowed(context.Context, uuid.UUID, uuid.UUID, modules.Module) bool { return true }

type fx struct {
	t               *testing.T
	ctx             context.Context
	db              *database.DB
	jobs            *jobs.Service
	ch              *changes.Service
	svc             *Service
	cat             *winmod.Catalog
	super           string
	ks              *fakeKS
	step            *stepper
	acme, hq, annex uuid.UUID
}

func newFx(t *testing.T) *fx {
	t.Helper()
	inst := testdb.New(t)
	f := &fx{t: t, ctx: context.Background(), db: inst.DB, step: &stepper{}, super: inst.SuperDSN}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	f.jobs = jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	f.ch = changes.New(inst.DB, f.jobs, logger, log)
	f.svc = New()
	cat, err := winmod.NewCatalog(f.svc.Actions()...)
	f.cat = cat
	if err != nil {
		t.Fatal(err)
	}
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: make([]byte, 32)})
	if err != nil {
		t.Fatal(err)
	}
	f.jobs.SetWinmod(cat, allow{}, sealer)
	f.jobs.SetStepUp(f.step)
	f.ks = &fakeKS{f: f, audit: logger}
	f.svc.Wire(inst.DB, logger, f.ks, f.jobs, f.ch, log)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.annex = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Annex') RETURNING id`, f.acme)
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

func (f *fx) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fx) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fx) user(email string, as ...rbac.Assignment) access.Caller {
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

func (f *fx) device(site uuid.UUID, name string) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at,
			agent_version, agent_accepts_build, agent_accepts)
		SELECT organization_id, id, $2, $2, 'linux', $3, now(), now(), '1.0', '1.0',
			ARRAY['job.native', 'job.params', 'native.linux_ssh.v1', 'job.native.lane'] FROM sites WHERE id = $1 RETURNING id`, site, name, key)
}

func pubKey(t *testing.T) (line, fp string) {
	t.Helper()
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	k, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(k))), ssh.FingerprintSHA256(k)
}

func (f *fx) sealed(t *testing.T, path string) SealedKey {
	line, fp := pubKey(t)
	return SealedKey{Path: path, KeyType: "ed25519", Bits: 256, Fingerprint: fp, PublicKey: line, CredentialID: uuid.NewString(), KeyID: uuid.NewString(),
		Enc: base64.StdEncoding.EncodeToString([]byte("enc")), CT: base64.StdEncoding.EncodeToString([]byte("ct"))}
}

// event is a finished action as the result hook sees it.
func (f *fx) event(t *testing.T, name string, device uuid.UUID, params string, data any) jobs.WinmodResultEvent {
	t.Helper()
	a, _ := f.cat.Lookup(Name(name))
	raw, _ := json.Marshal(data)
	var org, site uuid.UUID
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, device).Scan(&org, &site)
	}); err != nil {
		t.Fatal(err)
	}
	line, _ := json.Marshal(map[string]any{"ok": true, "version": 1, "data": json.RawMessage(raw)})
	return jobs.WinmodResultEvent{Action: a, DeviceID: device, OrgID: org, SiteID: site, Params: []byte(params), Stdout: winmod.ResultPrefix + string(line),
		Result: &winmod.Result{OK: true, Version: 1, Data: raw}}
}

func (f *fx) hook(ev jobs.WinmodResultEvent) error {
	return f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return f.svc.onResult(f.ctx, tx, ev) })
}

// Backups and regeneration store versioned rows: a regenerated key adds a row and supersedes the old one, a repeated
// backup of the same key adds nothing, and the rows outlive a hard-deleted device.
func TestHooksStoreVersionedRows(t *testing.T) {
	f := newFx(t)
	dev := f.device(f.hq, "web1")
	path := "/etc/ssh/ssh_host_ed25519_key"
	k1 := f.sealed(t, path)
	if err := f.hook(f.event(t, ActHostKeyBackup, dev, `{}`, Sealed{Sealed: []SealedKey{k1}})); err != nil {
		t.Fatal(err)
	}
	if err := f.hook(f.event(t, ActHostKeyBackup, dev, `{}`, Sealed{Sealed: []SealedKey{k1}})); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM ssh_keys WHERE device_id = $1`, dev); n != 1 {
		t.Fatalf("a repeated backup made %d rows", n)
	}
	if n := f.count(`SELECT count(*) FROM credentials WHERE kind = 'ssh_host_key'`); n != 1 {
		t.Fatalf("a repeated backup made %d credentials", n)
	}
	k2 := f.sealed(t, path)
	if err := f.hook(f.event(t, ActHostKeyRegenerate, dev, `{"opId":"`+uuid.NewString()+`"}`, Applied{Change: ChangeState{State: "armed"}, Sealed: []SealedKey{k2}})); err == nil {
		// The change row of this made-up operation does not exist: the host reported one the server does not know.
		t.Log("settling an unknown change was accepted")
	}
	if err := f.hook(f.event(t, ActHostKeyBackup, dev, `{}`, Sealed{Sealed: []SealedKey{k2}})); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM ssh_keys WHERE device_id = $1 AND path = $2`, dev, path); n != 2 {
		t.Fatalf("regenerating must keep both: %d rows", n)
	}
	if n := f.count(`SELECT count(*) FROM ssh_keys WHERE device_id = $1 AND superseded_at IS NOT NULL AND fingerprint_sha256 = $2`, dev, k1.Fingerprint); n != 1 {
		t.Error("the old key is not marked superseded")
	}
	// A user key pair, and a sealed key that does not fit its public half is refused.
	u := f.sealed(t, "/home/alice/.ssh/id_ed25519")
	u.LinuxUser = "alice"
	if err := f.hook(f.event(t, ActUserKeyGenerate, dev, `{}`, Generated{User: "alice", Sealed: []SealedKey{u}})); err != nil {
		t.Fatal(err)
	}
	bad := f.sealed(t, "/etc/ssh/ssh_host_rsa_key")
	_, bad.Fingerprint = pubKey(t)
	if err := f.hook(f.event(t, ActHostKeyBackup, dev, `{}`, Sealed{Sealed: []SealedKey{bad}})); err == nil {
		t.Error("a key whose fingerprint is not its public key's was kept")
	}
	// The device is hard-deleted: the rows stay, with its name.
	f.exec(`DELETE FROM devices WHERE id = $1`, dev)
	if n := f.count(`SELECT count(*) FROM ssh_keys WHERE device_id IS NULL AND device_name = 'web1'`); n != 3 {
		t.Fatalf("after the device was deleted %d rows remain, want 3", n)
	}
}

// A restore of another computer's key needs device.harden on both sites and is read through the keystore (audited
// there); another organization's key is not found; the key reaches the job only as a secret.
func TestRestorePermissions(t *testing.T) {
	f := newFx(t)
	src := f.device(f.annex, "old-web")
	dst := f.device(f.hq, "new-web")
	k := f.sealed(t, "/etc/ssh/ssh_host_ed25519_key")
	if err := f.hook(f.event(t, ActHostKeyBackup, src, `{}`, Sealed{Sealed: []SealedKey{k}})); err != nil {
		t.Fatal(err)
	}
	keyID := f.id(`SELECT id FROM ssh_keys WHERE device_id = $1`, src)
	hqAdmin := f.user("hq@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	orgAdmin := f.user("org@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	params := func() []byte {
		return []byte(`{"opId":"` + uuid.NewString() + `","computer":"new-web","keyId":"` + keyID.String() + `"}`)
	}
	a, _ := f.cat.Lookup(Name(ActHostKeyRestore))
	run := func(c access.Caller) (*winmod.Prepared, error) {
		var p *winmod.Prepared
		err := f.db.InTx(f.ctx, c.Scope, func(tx pgx.Tx) error {
			var plain map[string]any
			_ = json.Unmarshal(params(), &plain)
			var err error
			p, err = f.svc.prepareAction(ActHostKeyRestore)(f.ctx, tx, winmod.PrepareRequest{Caller: c, Action: a, Params: plain,
				Device: winmod.OperationDevice{ID: dst, Org: f.acme, Site: f.hq, Name: "new-web"}})
			return err
		})
		return p, err
	}
	// A site administrator of HQ cannot even see the Annex row.
	if _, err := run(hqAdmin); err == nil {
		t.Fatal("a site administrator restored a key of another site")
	}
	if len(f.ks.reads) != 0 {
		t.Fatal("the key was read for a refused request")
	}
	p, err := run(orgAdmin)
	if err != nil {
		t.Fatal(err)
	}
	if p.Secrets["secret"] != secretMarker || len(f.ks.reads) != 1 || !strings.HasPrefix(f.ks.reads[0], "ssh_restore:ssh_host_key:") {
		t.Errorf("the key did not come through the keystore's read: %v", f.ks.reads)
	}
	if p.Inject[ParamAction] != ActHostKeyRestore {
		t.Error("the agent is not told the action")
	}
	// The private key travels only as a job input (sealed to the agent): never in the parameters the job row stores.
	if inj, _ := json.Marshal(p.Inject); strings.Contains(string(inj), "PRIVATE KEY") || strings.Contains(string(inj), secretMarker) || strings.Contains(strings.ToLower(string(inj)), "privatekey") {
		t.Errorf("the key is among the stored parameters: %s", inj)
	}
	for _, pa := range a.Params {
		if strings.Contains(strings.ToLower(pa.Name), "private") || pa.Name == "secret" {
			t.Errorf("hostkey_restore accepts a plain key parameter: %s", pa.Name)
		}
	}
	// Another organization's computer: not found.
	other := f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	osite := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, other)
	odev := f.device(osite, "other-web")
	err = f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := f.svc.prepareAction(ActHostKeyRestore)(f.ctx, tx, winmod.PrepareRequest{Caller: access.System("t"), Action: a,
			Params: map[string]any{"keyId": keyID.String()}, Device: winmod.OperationDevice{ID: odev, Org: other, Site: osite}})
		return err
	})
	if err == nil {
		t.Error("a key crossed organizations")
	}
}

// config_apply: a technician is refused, tier 3 without step-up is refused, an apply without its preview is refused,
// and with one it arms the change and the computer's next write is revert_pending.
func TestApplyNeedsStepUpAndPreview(t *testing.T) {
	f := newFx(t)
	dev := f.device(f.hq, "web1")
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	op := uuid.NewString()
	params := `{"opId":"` + op + `","computer":"web1","maxAuthTries":4}`
	in := jobs.WinmodInput{DeviceID: dev, Action: Name(ActConfigApply), Params: json.RawMessage(params), Confirm: Name(ActConfigApply) + ":web1"}
	code := func(err error) string {
		if e, ok := apperr.As(err); ok {
			return e.Code
		}
		if err != nil {
			return err.Error()
		}
		return ""
	}
	if _, err := f.jobs.RunWinmod(f.ctx, tech, in); err == nil {
		t.Fatal("a technician changed sshd")
	}
	f.step.ok = true
	if got := code(func() error { _, err := f.jobs.RunWinmod(f.ctx, admin, in); return err }()); got != changes.CodePreviewRequired {
		t.Fatalf("without a preview: %q", got)
	}
	// The preview of the same specification (the confirmation is no part of it).
	pv := f.event(t, ActConfigPreview, dev, `{"opId":"`+op+`","maxAuthTries":4,"action":"config_preview"}`, Preview{Allowed: true})
	if err := f.hook(pv); err != nil {
		t.Fatal(err)
	}
	f.step.ok = false
	if got := code(func() error { _, err := f.jobs.RunWinmod(f.ctx, admin, in); return err }()); got != "step_up_required" {
		t.Fatalf("without a step-up: %q", got)
	}
	f.step.ok = true
	if _, err := f.jobs.RunWinmod(f.ctx, admin, in); err != nil {
		t.Fatalf("with a preview: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM device_changes WHERE id = $1 AND status = 'armed' AND module = 'linux_ssh'`, uuid.MustParse(op)); n != 1 {
		t.Fatal("the change was not opened")
	}
	// The change blocks the next write on this computer, but not a read.
	restart := jobs.WinmodInput{DeviceID: dev, Action: Name(ActServiceRestart), Params: json.RawMessage(`{"computer":"web1"}`), Confirm: Name(ActServiceRestart) + ":web1"}
	if got := code(func() error { _, err := f.jobs.RunWinmod(f.ctx, admin, restart); return err }()); got != changes.CodeRevertPending {
		t.Fatalf("a write during an open change: %q", got)
	}
	if _, err := f.jobs.RunWinmod(f.ctx, admin, jobs.WinmodInput{DeviceID: dev, Action: Name(ActStatus)}); err != nil {
		t.Fatalf("a read during an open change: %v", err)
	}
}

// The library's deployer sends the public line with the typed confirmation; no job, run output, audit row or key
// record holds private key text.
func TestDeployerAndNoPrivateText(t *testing.T) {
	f := newFx(t)
	dev := f.device(f.hq, "web1")
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	line, _ := pubKey(t)
	f.step.ok = true
	f.svc.run = f.jobs
	job, err := f.svc.AddAuthorizedKey(f.ctx, admin, dev, "alice", line)
	if err != nil || job == uuid.Nil {
		t.Fatalf("deploy: %v %#v", err, err)
	}
	if _, err := f.svc.AddAuthorizedKey(f.ctx, admin, dev, "alice", "command=\"x\" "+line); err == nil {
		t.Error("a line with a command option was deployed")
	}
	k := f.sealed(t, "/etc/ssh/ssh_host_ed25519_key")
	ev := f.event(t, ActHostKeyBackup, dev, `{}`, Sealed{Sealed: []SealedKey{k}})
	if err := f.hook(ev); err != nil {
		t.Fatal(err)
	}
	for _, q := range []string{
		`SELECT count(*) FROM ssh_keys WHERE to_jsonb(ssh_keys)::text ~ 'PRIVATE KEY|OPENSSH PRIVATE|` + secretMarker + `'`,
		`SELECT count(*) FROM jobs WHERE to_jsonb(jobs)::text ~ 'PRIVATE KEY|OPENSSH PRIVATE|` + secretMarker + `'`,
		`SELECT count(*) FROM audit_log WHERE to_jsonb(audit_log)::text ~ 'PRIVATE KEY|OPENSSH PRIVATE|` + secretMarker + `'`,
		`SELECT count(*) FROM winmod_run_results WHERE to_jsonb(winmod_run_results)::text ~ 'PRIVATE KEY|` + secretMarker + `'`,
	} {
		if n := f.superCount(q); n != 0 {
			t.Errorf("private key text found: %s", q)
		}
	}
}

// superCount reads as the database owner, who sees every table whole.
func (f *fx) superCount(sql string) int {
	f.t.Helper()
	conn, err := pgx.Connect(f.ctx, f.super)
	if err != nil {
		f.t.Fatal(err)
	}
	defer conn.Close(f.ctx)
	var n int
	if err := conn.QueryRow(f.ctx, sql).Scan(&n); err != nil {
		f.t.Fatal(err)
	}
	return n
}
