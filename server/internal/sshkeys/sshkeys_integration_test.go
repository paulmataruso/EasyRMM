//go:build integration

package sshkeys_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/keystored"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/sshkeys"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

const pass = "a passphrase typed into the console"

type ctxUser struct{}

type stepper struct {
	mu sync.Mutex
	ok map[uuid.UUID]bool
}

func (s *stepper) VerifyStepUp(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if id, _ := ctx.Value(ctxUser{}).(uuid.UUID); s.ok[id] {
		return nil
	}
	return httpapi.ErrStepUpRequired
}

func (s *stepper) set(id uuid.UUID) {
	s.mu.Lock()
	s.ok[id] = true
	s.mu.Unlock()
}

type deployer struct {
	got []string
}

func (d *deployer) AddAuthorizedKey(_ context.Context, _ access.Caller, dev uuid.UUID, user, line string) (uuid.UUID, error) {
	d.got = append(d.got, dev.String()+"|"+user+"|"+line)
	return uuid.New(), nil
}

// fx is a real keystore (a passphrase one, as the owner's host), a real
// database and the library on them.
type fx struct {
	t     *testing.T
	ctx   context.Context
	db    *database.DB
	ks    *keystored.Keystore
	sock  string
	state string
	stop  context.CancelFunc
	done  chan struct{}
	kss   *keystore.Service
	lib   *sshkeys.Service
	step  *stepper
	dep   *deployer
	acme  uuid.UUID
	hq    uuid.UUID
	dev   uuid.UUID
	super string
}

func newFx(t *testing.T) *fx {
	t.Helper()
	inst := testdb.New(t)
	f := &fx{t: t, ctx: context.Background(), db: inst.DB, step: &stepper{ok: map[uuid.UUID]bool{}}, dep: &deployer{}, super: inst.SuperDSN}
	dir, err := os.MkdirTemp("", "sshkeys")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	f.sock, f.state = filepath.Join(dir, "ks.sock"), filepath.Join(dir, "state")
	f.start()
	t.Cleanup(f.stopKeystore)
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.DiscardHandler)
	al := audit.New(f.db, nil)
	f.kss = keystore.New(f.db, al, &keystore.Client{Path: f.sock, Timeout: 30 * time.Second}, jobkeys.Static(priv), log)
	f.kss.SetStepUp(f.step)
	f.lib = sshkeys.New(f.db, al, f.kss)
	f.lib.SetStepUp(f.step)
	f.lib.SetDeployer(f.dep)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.dev = f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, mesh_node_id) VALUES ($1, $2, 'web1', 'web1', 'linux', 'node//web1') RETURNING id`, f.acme, f.hq)
	return f
}

func (f *fx) start() {
	f.t.Helper()
	ks, err := keystored.Open(keystored.Options{Dir: f.state, HasTPM: func() bool { return false }})
	if err != nil {
		f.t.Fatal(err)
	}
	f.ks = ks
	ln, err := keystored.Listen(f.sock, 0o660)
	if err != nil {
		f.t.Fatal(err)
	}
	uid := uint32(os.Getuid()) //nolint:gosec // a uid
	srv := &keystored.Server{KS: ks, ServiceUIDs: []uint32{uid}, AdminUID: uid, ConsoleSetup: true}
	ctx, cancel := context.WithCancel(context.Background())
	f.stop, f.done = cancel, make(chan struct{})
	go func() { _ = srv.Serve(ctx, ln, nil); close(f.done) }()
}

func (f *fx) stopKeystore() {
	if f.stop != nil {
		f.stop()
		<-f.done
		f.stop = nil
	}
	if f.ks != nil {
		f.ks.Close()
		f.ks = nil
	}
}

func (f *fx) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fx) str(sql string, args ...any) string {
	f.t.Helper()
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&s) }); err != nil {
		f.t.Fatal(err)
	}
	return s
}

// superStr reads as the database owner, who sees every table whole.
func (f *fx) superStr(sql string) string {
	f.t.Helper()
	conn, err := pgx.Connect(f.ctx, f.super)
	if err != nil {
		f.t.Fatal(err)
	}
	defer conn.Close(f.ctx)
	var s string
	if err := conn.QueryRow(f.ctx, sql).Scan(&s); err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *fx) person(email string, role rbac.Role, org uuid.UUID) (access.Caller, context.Context) {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	a := rbac.Assignment{Role: role}
	if role == rbac.RoleSuperAdmin {
		f.id(`INSERT INTO role_assignments (user_id, role) VALUES ($1, $2) RETURNING user_id`, id, role)
	} else {
		a.OrganizationID = org
		f.id(`INSERT INTO role_assignments (user_id, role, organization_id) VALUES ($1, $2, $3) RETURNING user_id`, id, role, org)
	}
	p, err := rbac.NewPrincipal(id, []rbac.Assignment{a})
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email}), context.WithValue(f.ctx, ctxUser{}, id)
}

// readyKeystore sets the keystore up, proves its recovery and returns.
func (f *fx) readyKeystore() {
	f.t.Helper()
	admin, ctx := f.person("root@example.com", rbac.RoleSuperAdmin, uuid.Nil)
	f.step.set(admin.Actor.ID)
	if _, err := f.kss.SetUp(ctx, admin, keystore.ModePassphrase, []byte(pass)); err != nil {
		f.t.Fatal(err)
	}
	if _, err := f.kss.RecoveryBundle(ctx, admin, 1); err != nil {
		f.t.Fatal(err)
	}
	if _, err := f.kss.ConfirmRecovery(ctx, admin, 1); err != nil {
		f.t.Fatal(err)
	}
}

func code(err error) string {
	if e, ok := apperr.As(err); ok {
		return e.Code
	}
	return ""
}

// noPrivateKeyText fails if any text the system keeps in the open holds a
// private key: the credentials and library, the audit log, the jobs.
func (f *fx) noPrivateKeyText(what string) {
	f.t.Helper()
	for _, q := range []string{
		`SELECT coalesce(string_agg(to_json(t)::text, ' '), '') FROM ssh_library_keys t`,
		`SELECT coalesce(string_agg(to_json(t)::text, ' '), '') FROM credentials t`,
		`SELECT coalesce(string_agg(to_json(t)::text, ' '), '') FROM audit_log t`,
		`SELECT coalesce(string_agg(to_json(t)::text, ' '), '') FROM jobs t`,
		`SELECT coalesce(string_agg(to_json(t)::text, ' '), '') FROM job_runs t`,
	} {
		got := f.superStr(q)
		for _, bad := range []string{"PRIVATE KEY", "OPENSSH", "b3BlbnNzaC1rZXktdjE"} {
			if strings.Contains(got, bad) {
				f.t.Fatalf("%s: %q found by %s", what, bad, q)
			}
		}
	}
}

func TestLibrary(t *testing.T) {
	f := newFx(t)
	f.readyKeystore()
	admin, actx := f.person("admin@acme.test", rbac.RoleOrgAdmin, f.acme)
	f.step.set(admin.Actor.ID)
	tech, tctx := f.person("tech@acme.test", rbac.RoleTechnician, f.acme)
	f.step.set(tech.Actor.ID)

	// Generate each type.
	var keys []*sshkeys.Key
	for _, in := range []sshkeys.GenerateInput{
		{Name: "default"}, {Name: "ec", Type: "ecdsa", Bits: 384}, {Name: "rsa", Type: "rsa"},
	} {
		k, err := f.lib.Generate(actx, admin, f.acme, in)
		if err != nil || !k.HasPrivate || k.Fingerprint == "" {
			t.Fatalf("generate %s: %+v %v", in.Name, k, err)
		}
		keys = append(keys, k)
	}
	if keys[0].KeyType != "ed25519" || keys[1].Bits != 384 || keys[2].Bits != 3072 {
		t.Errorf("types: %+v %+v %+v", keys[0], keys[1], keys[2])
	}
	f.noPrivateKeyText("after generating")

	// Same name or key twice is refused; a technician cannot manage.
	if _, err := f.lib.Generate(actx, admin, f.acme, sshkeys.GenerateInput{Name: "DEFAULT"}); code(err) != "duplicate_key" {
		t.Errorf("a name twice: %v", err)
	}
	if _, err := f.lib.Generate(tctx, tech, f.acme, sshkeys.GenerateInput{Name: "t"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a technician generated: %v", err)
	}
	if _, err := f.lib.List(tctx, tech, f.acme); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a technician listed: %v", err)
	}
	if l, err := f.lib.List(actx, admin, f.acme); err != nil || len(l) != 3 || l[0].Name != "default" {
		t.Fatalf("list: %v %v", l, err)
	}

	// Import: a bad key, a protected one, a public one, a duplicate.
	if _, err := f.lib.Import(actx, admin, f.acme, sshkeys.ImportInput{Name: "bad", PrivateKey: "nonsense"}); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("a bad private key: %v", err)
	}
	if _, err := f.lib.Import(actx, admin, f.acme, sshkeys.ImportInput{Name: "both", PrivateKey: "x", PublicKey: "y"}); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("both: %v", err)
	}
	other, err := f.lib.Generate(actx, admin, f.acme, sshkeys.GenerateInput{Name: "src"})
	if err != nil {
		t.Fatal(err)
	}
	pubOnly, err := f.lib.Import(actx, admin, f.acme, sshkeys.ImportInput{Name: "colleague", PublicKey: "ssh-ed25519 " + strings.Fields(other.PublicKey)[1] + " bob@laptop"})
	if code(err) != "duplicate_key" {
		t.Fatalf("a public key already in the library: %v %v", pubOnly, err)
	}
	outside, _ := sshGen(t)
	pubOnly, err = f.lib.Import(actx, admin, f.acme, sshkeys.ImportInput{Name: "colleague", PublicKey: outside.pub + " bob@laptop"})
	if err != nil || pubOnly.HasPrivate || pubOnly.Comment != "bob@laptop" || pubOnly.Origin != "imported" {
		t.Fatalf("public only: %+v %v", pubOnly, err)
	}
	if _, err := f.lib.Reveal(actx, admin, pubOnly.ID, sshkeys.RevealInput{Reason: "x", Confirm: pubOnly.Name}); code(err) != "no_private_key" {
		t.Errorf("revealing a public-only entry: %v", err)
	}
	mine, _ := sshGen(t)
	imp, err := f.lib.Import(actx, admin, f.acme, sshkeys.ImportInput{Name: "imported", PrivateKey: mine.priv})
	if err != nil || !imp.HasPrivate || imp.Fingerprint != mine.fp {
		t.Fatalf("private import: %+v %v", imp, err)
	}
	f.noPrivateKeyText("after importing")

	// Reveal: typed name, reason, step-up, right.
	k := keys[0]
	if _, err := f.lib.Reveal(tctx, tech, k.ID, sshkeys.RevealInput{Reason: "r", Confirm: k.Name}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a technician revealed: %v", err)
	}
	if _, err := f.lib.Reveal(actx, admin, k.ID, sshkeys.RevealInput{Reason: "r", Confirm: "wrong"}); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("wrong confirm: %v", err)
	}
	if _, err := f.lib.Reveal(actx, admin, k.ID, sshkeys.RevealInput{Confirm: k.Name}); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("no reason: %v", err)
	}
	noStep, nctx := f.person("nostep@acme.test", rbac.RoleOrgAdmin, f.acme)
	if _, err := f.lib.Reveal(nctx, noStep, k.ID, sshkeys.RevealInput{Reason: "r", Confirm: k.Name}); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Errorf("no step-up: %v", err)
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action IN ('ssh_key.show','ssh_key.download')`); n != "0" {
		t.Errorf("%s show records before any reveal", n)
	}
	res, err := f.lib.Reveal(actx, admin, k.ID, sshkeys.RevealInput{Reason: "move it to the new laptop", Confirm: k.Name, Download: true})
	if err != nil {
		t.Fatalf("reveal: %v", err)
	}
	signer, err := ssh.ParsePrivateKey(res.Secret)
	if err != nil || ssh.FingerprintSHA256(signer.PublicKey()) != k.Fingerprint || res.Filename != "id_ed25519" {
		t.Fatalf("the revealed key: %v %s", err, res.Filename)
	}
	res.Wipe()
	if got := f.str(`SELECT string_agg(action || ':' || outcome, ',' ORDER BY id) FROM audit_log WHERE action IN ('credential.reveal','ssh_key.download','ssh_key.show')`); got != "credential.reveal:denied,credential.reveal:success,ssh_key.download:success" {
		t.Errorf("audit of a download: %s", got)
	}
	f.noPrivateKeyText("after revealing")

	// Filenames follow the type.
	for i, want := range map[int]string{1: "id_ecdsa", 2: "id_rsa"} {
		r, err := f.lib.Reveal(actx, admin, keys[i].ID, sshkeys.RevealInput{Reason: "r", Confirm: keys[i].Name})
		if err != nil || r.Filename != want {
			t.Errorf("reveal %d: %v", i, err)
			continue
		}
		r.Wipe()
	}

	// Sealed keystore: generating still works (sealing needs the public key
	// only), revealing waits for the passphrase.
	f.stopKeystore()
	f.start()
	f.kss.RefreshStatus(f.ctx)
	if st, _ := f.kss.ReadinessOf(actx, admin, f.acme); st.State != keystore.ReadinessSealed || !st.CanSeal || st.CanOpen {
		t.Fatalf("readiness: %+v", st)
	}
	sealed, err := f.lib.Generate(actx, admin, f.acme, sshkeys.GenerateInput{Name: "made while sealed"})
	if err != nil || !sealed.HasPrivate {
		t.Fatalf("generate while sealed: %v", err)
	}
	if _, err := f.lib.Reveal(actx, admin, sealed.ID, sshkeys.RevealInput{Reason: "r", Confirm: sealed.Name}); err == nil {
		t.Error("revealed from a sealed keystore")
	}
	f.noPrivateKeyText("after sealed work")

	// Deploy: the public line only, within the key's organization, with the right.
	if _, err := f.lib.Deploy(actx, admin, k.ID, sshkeys.DeployInput{DeviceID: f.dev, LinuxUser: "root; rm"}); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("a bad account name: %v", err)
	}
	job, err := f.lib.Deploy(actx, admin, k.ID, sshkeys.DeployInput{DeviceID: f.dev, LinuxUser: "admin"})
	if err != nil || job == uuid.Nil || len(f.dep.got) != 1 || !strings.HasPrefix(f.dep.got[0], f.dev.String()+"|admin|ssh-ed25519 ") || strings.Contains(f.dep.got[0], "PRIVATE") {
		t.Fatalf("deploy: %v %v", job, f.dep.got)
	}
	if _, err := f.lib.Deploy(tctx, tech, k.ID, sshkeys.DeployInput{DeviceID: f.dev, LinuxUser: "admin"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a technician deployed: %v", err)
	}
	// Without the second factor a deploy is refused and nothing is sent.
	noStepDeploy, nsctx := f.person("nostep-deploy@acme.test", rbac.RoleOrgAdmin, f.acme)
	if _, err := f.lib.Deploy(nsctx, noStepDeploy, k.ID, sshkeys.DeployInput{DeviceID: f.dev, LinuxUser: "admin"}); !errors.Is(err, httpapi.ErrStepUpRequired) || len(f.dep.got) != 1 {
		t.Errorf("a deploy without step-up: %v (%d sent)", err, len(f.dep.got))
	}
	globex := f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	gs := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, globex)
	gd := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, mesh_node_id) VALUES ($1, $2, 'g1', 'g1', 'linux', 'node//g1') RETURNING id`, globex, gs)
	if _, err := f.lib.Deploy(actx, admin, k.ID, sshkeys.DeployInput{DeviceID: gd, LinuxUser: "admin"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a computer of another organization: %v", err)
	}
	// Another organization's admin sees nothing of this library.
	ga, gctx := f.person("admin@globex.test", rbac.RoleOrgAdmin, globex)
	if _, err := f.lib.Reveal(gctx, ga, k.ID, sshkeys.RevealInput{Reason: "r", Confirm: k.Name}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization revealed: %v", err)
	}

	// The other limits hold.
	for name, in := range map[string]sshkeys.GenerateInput{
		"long name": {Name: strings.Repeat("n", 81)}, "no name": {Name: " "}, "long comment": {Name: "c", Comment: strings.Repeat("c", 81)},
		"bad type": {Name: "t", Type: "dsa"}, "bad bits": {Name: "t", Type: "rsa", Bits: 1024},
	} {
		if _, err := f.lib.Generate(actx, admin, f.acme, in); !errors.Is(err, apperr.ErrInvalid) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if n := f.str(`SELECT count(*)::text FROM credentials WHERE kind = 'ssh_key'`); n != "6" {
		t.Errorf("a refused request left a sealed key behind: %s keys", n)
	}
	f.lib.SetDeployer(nil)
	if _, err := f.lib.Deploy(actx, admin, k.ID, sshkeys.DeployInput{DeviceID: f.dev, LinuxUser: "admin"}); code(err) != "ssh_not_available" {
		t.Errorf("no deployer: %v", err)
	}
	if _, err := f.lib.Rename(actx, admin, keys[1].ID, "RSA"); code(err) != "duplicate_key" {
		t.Errorf("rename to a name taken: %v", err)
	}
	if err := f.lib.Delete(actx, admin, pubOnly.ID, pubOnly.Name); err != nil {
		t.Errorf("deleting a public-only entry: %v", err)
	}

	// Rename and delete: delete needs step-up and the name; it removes the
	// sealed key as well.
	if r, err := f.lib.Rename(actx, admin, k.ID, "renamed"); err != nil || r.Name != "renamed" {
		t.Fatalf("rename: %v", err)
	}
	if err := f.lib.Delete(nctx, noStep, k.ID, "renamed"); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Errorf("delete without step-up: %v", err)
	}
	if err := f.lib.Delete(actx, admin, k.ID, "default"); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("delete with the old name: %v", err)
	}
	cred := f.str(`SELECT credential_id::text FROM ssh_library_keys WHERE id = $1`, k.ID)
	if err := f.lib.Delete(actx, admin, k.ID, "renamed"); err != nil {
		t.Fatalf("delete: %v", err)
	}
	if n := f.str(`SELECT count(*)::text FROM credentials WHERE id = $1`, cred); n != "0" {
		t.Errorf("the sealed key is still stored")
	}
	if got := f.str(`SELECT string_agg(action, ',' ORDER BY id) FROM audit_log WHERE action LIKE 'ssh_key.%'`); !strings.Contains(got, "ssh_key.delete") || !strings.Contains(got, "ssh_key.generate") || !strings.Contains(got, "ssh_key.import") {
		t.Errorf("audit: %s", got)
	}

	// Odd requests: the system itself, an unknown key, bad names and comments.
	sys := access.System("test")
	if _, err := f.lib.List(f.ctx, sys, f.acme); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("the system listed: %v", err)
	}
	if _, err := f.lib.Reveal(actx, admin, uuid.New(), sshkeys.RevealInput{Reason: "r", Confirm: "x"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("an unknown key: %v", err)
	}
	if _, err := f.lib.Rename(actx, admin, keys[1].ID, " "); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("an empty name: %v", err)
	}
	if _, err := f.lib.Import(actx, admin, f.acme, sshkeys.ImportInput{Name: "", PublicKey: outside.pub}); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("import without a name: %v", err)
	}
	if _, err := f.lib.Import(actx, admin, f.acme, sshkeys.ImportInput{Name: "c", PublicKey: outside.pub, Comment: strings.Repeat("c", 81)}); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("import with a long comment: %v", err)
	}
	long, _ := sshGen(t)
	lk, err := f.lib.Import(actx, admin, f.acme, sshkeys.ImportInput{Name: "long line comment", PublicKey: long.pub + " " + strings.Repeat("x", 90)})
	if err != nil || lk.Comment != "" || lk.AuthorizedLine() != lk.PublicKey {
		t.Errorf("a long comment in the line: %+v %v", lk, err)
	}
	if pubOnly.AuthorizedLine() != pubOnly.PublicKey+" bob@laptop" {
		t.Errorf("authorized line: %s", pubOnly.AuthorizedLine())
	}
	f.lib.SetStepUp(nil)
	if err := f.lib.Delete(actx, admin, lk.ID, lk.Name); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("delete with no step-up check: %v", err)
	}
	f.noPrivateKeyText("at the end")
}

type outsideKey struct{ priv, pub, fp string }

// sshGen makes a key outside the library, as a person would on a laptop.
func sshGen(t *testing.T) (outsideKey, ssh.Signer) {
	t.Helper()
	_, k, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	block, err := ssh.MarshalPrivateKey(k, "laptop")
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(k)
	if err != nil {
		t.Fatal(err)
	}
	return outsideKey{
		priv: string(pem.EncodeToMemory(block)),
		pub:  strings.TrimSpace(string(ssh.MarshalAuthorizedKey(signer.PublicKey()))),
		fp:   ssh.FingerprintSHA256(signer.PublicKey()),
	}, signer
}
