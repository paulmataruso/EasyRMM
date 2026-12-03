//go:build integration

package tlsauthority

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"net"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/pki"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/tlstrust"
)

type asked struct {
	devices []uuid.UUID
	target  tlstrust.Target
}

type rig struct {
	t        *testing.T
	ctx      context.Context
	db       *database.DB
	sealer   *secrets.Sealer
	served   *pki.Authority
	svc      *Service
	asks     []asked
	restarts int
	org      uuid.UUID
	site     uuid.UUID
	by       audit.Actor
}

func (r *rig) Ask(_ context.Context, devices []uuid.UUID, t tlstrust.Target, _ bool) error {
	r.asks = append(r.asks, asked{devices, t})
	return nil
}

func newRig(t *testing.T) *rig {
	t.Helper()
	inst := testdb.New(t)
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	key, err := secrets.ParseKey("k1", base64.StdEncoding.EncodeToString(raw))
	if err != nil {
		t.Fatal(err)
	}
	sealer, _ := secrets.NewSealer(key)
	ctx := context.Background()
	served, err := pki.Load(ctx, inst.DB, sealer)
	if err != nil {
		t.Fatal(err)
	}
	if err := served.SetAddresses(ctx, []string{"rmm.example.com"}, []net.IP{net.ParseIP("10.0.0.5")}); err != nil {
		t.Fatal(err)
	}
	r := &rig{t: t, ctx: ctx, db: inst.DB, sealer: sealer, served: served, by: audit.SystemActor("test")}
	r.svc = New(Deps{DB: inst.DB, Audit: audit.New(inst.DB, nil), Sealer: sealer, Served: served, Trust: r,
		Hosts: func() []string { return []string{"rmm.example.com", "10.0.0.5"} }, Restart: func() { r.restarts++ }})
	r.exec(`INSERT INTO organizations (name) VALUES ('Acme')`)
	_ = r.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id FROM organizations LIMIT 1`).Scan(&r.org)
	})
	r.exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ')`, r.org)
	_ = r.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id FROM sites LIMIT 1`).Scan(&r.site)
	})
	return r
}

func (r *rig) exec(sql string, args ...any) {
	r.t.Helper()
	if err := r.db.InTx(r.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(r.ctx, sql, args...); return err }); err != nil {
		r.t.Fatal(err)
	}
}

// device enrolls one, seen now, reporting the authorities given (nil: none reported).
func (r *rig) device(name string, authorities []string) uuid.UUID {
	r.t.Helper()
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	id := uuid.New()
	r.exec(`INSERT INTO devices (id, organization_id, site_id, name, hostname, os_description, platform, agent_public_key, enrolled_at, agent_last_seen_at, agent_authorities)
		VALUES ($1, $2, $3, $4, $4, 'Linux', 'linux', $5, now(), now(), $6)`, id, r.org, r.site, name, []byte(pub), authorities)
	return id
}

func (r *rig) actions() string {
	var out []string
	_ = r.db.ReadTx(r.ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(r.ctx, `SELECT action FROM audit_log WHERE action LIKE 'tls.authority_%' ORDER BY id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var a string
			_ = rows.Scan(&a)
			out = append(out, a)
		}
		return rows.Err()
	})
	return strings.Join(out, ",")
}

func is(t *testing.T, err error, want *apperr.Error) {
	t.Helper()
	if !errors.Is(err, want) {
		t.Fatalf("error %v, want %v", err, want)
	}
}

func TestTheWholeReplacement(t *testing.T) {
	r := newRig(t)
	oldFP := pki.FingerprintHex(r.served.DER())
	behind := r.device("behind", []string{oldFP})
	silent := r.device("silent", nil)
	r.device("ready", []string{oldFP})

	is(t, errOf(r.svc.Switch(r.ctx, r.by, false)), ErrNone)
	is(t, errOf(r.svc.Finish(r.ctx, r.by)), ErrNone)
	is(t, errOf(r.svc.Rollback(r.ctx, r.by)), ErrNone)
	is(t, r.svc.Resend(r.ctx), ErrNone)

	st, err := r.svc.Begin(r.ctx, r.by)
	if err != nil {
		t.Fatal(err)
	}
	if st.Phase != pki.PhaseBoth || st.Old != oldFP || st.New == "" || st.Agents.OldOnly != 2 || st.Agents.NotReporting != 1 || st.Total != 3 {
		t.Fatalf("after begin: %+v", st)
	}
	// Each host got the question, with the new authority to add.
	if len(r.asks) != 2 || len(r.asks[0].devices) != 3 || len(r.asks[0].target.AddCerts) != 1 || pki.FingerprintHex(r.asks[0].target.AddCerts[0]) != st.New {
		t.Fatalf("asked %+v", r.asks)
	}
	is(t, errOf(r.svc.Begin(r.ctx, r.by)), ErrPending)

	// The switch is refused while agents trust the old authority alone, and says how many.
	_, err = r.svc.Switch(r.ctx, r.by, false)
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Code != errBehind || ae.Counts["oldOnly"] != 2 || ae.Counts["notReporting"] != 1 {
		t.Fatalf("switch with agents behind: %v", err)
	}
	if r.restarts != 0 {
		t.Fatal("a refused switch restarted the server")
	}
	is(t, errOf(r.svc.Finish(r.ctx, r.by)), ErrNotSwitched)

	// The agents learn the new authority (by reporting it).
	r.exec(`UPDATE devices SET agent_authorities = $1 WHERE id = $2`, []string{oldFP, st.New}, behind)
	r.exec(`UPDATE devices SET agent_authorities = $1 WHERE id = $2`, []string{oldFP, st.New}, silent)
	r.exec(`UPDATE devices SET agent_authorities = $1 WHERE name = 'ready'`, []string{st.New, oldFP})
	// The EasyPatch agents hold one authority each: they are counted and never stand in the way.
	r.exec(`UPDATE devices SET patch_agent_authority = $1 WHERE id = $2`, oldFP, behind)
	r.exec(`UPDATE devices SET patch_agent_authority = $1 WHERE id = $2`, st.New, silent)
	r.exec(`UPDATE devices SET patch_agent_authority = 'none' WHERE name = 'ready'`)
	if st, _ = r.svc.Status(r.ctx); st.Agents.Both != 3 || st.Agents.Behind() != 0 || st.Agents.Patch != (PatchCounts{Old: 1, New: 1}) {
		t.Fatalf("agents: %+v", st.Agents)
	}
	if err := r.svc.Resend(r.ctx); err != nil || len(r.asks) != 4 {
		t.Fatalf("resend: %v, %d questions", err, len(r.asks))
	}

	st, err = r.svc.Switch(r.ctx, r.by, false)
	if err != nil {
		t.Fatal(err)
	}
	if st.Phase != pki.PhaseSwitched || st.Old != oldFP || !st.RestartPending || r.restarts != 1 {
		t.Fatalf("after switch: %+v, %d restarts", st, r.restarts)
	}
	is(t, errOf(r.svc.Switch(r.ctx, r.by, false)), ErrSwitched)
	// Not finished until the server serves the new authority.
	if _, err := r.svc.Finish(r.ctx, r.by); err == nil || !strings.Contains(err.Error(), "restarted") && !isCode(err, "authority_restart_pending") {
		t.Fatalf("finish before the restart: %v", err)
	}
	// The restart: the server loads what the database holds.
	next, err := pki.Load(r.ctx, r.db, r.sealer)
	if err != nil {
		t.Fatal(err)
	}
	r.svc.d.Served = next
	st, err = r.svc.Finish(r.ctx, r.by)
	if err != nil || st.Phase != pki.PhaseNone || st.RestartPending {
		t.Fatalf("finish: %+v %v", st, err)
	}
	// Finishing asks every agent that lists the old authority to take it out, when the
	// server's certificate verifies without it.
	if st.Removal == nil || st.Removal.Old != oldFP || st.Removal.Remaining != 3 || st.Removal.Total != 3 {
		t.Fatalf("the removal after finish: %+v", st.Removal)
	}
	last := r.asks[len(r.asks)-1]
	if len(r.asks) != 6 || len(last.devices) != 3 || len(last.target.RemoveCerts) != 1 || last.target.RemoveCerts[0] != oldFP ||
		len(last.target.AddCerts) != 0 || last.target.Chains[0].Purpose != agentproto.TrustTarget {
		t.Fatalf("asked after finish: %d questions, %+v", len(r.asks), last)
	}
	is(t, errOf(r.svc.Finish(r.ctx, r.by)), ErrNone)
	// Asking again changes nothing else; agents that took it out stop counting.
	r.exec(`UPDATE devices SET agent_authorities = $1 WHERE id = $2`, []string{pki.FingerprintHex(next.DER())}, behind)
	st, err = r.svc.Remove(r.ctx, r.by)
	if err != nil || st.Removal == nil || st.Removal.Remaining != 2 || len(r.asks) != 8 || len(r.asks[7].devices) != 2 {
		t.Fatalf("remove: %+v %v (%d questions)", st.Removal, err, len(r.asks))
	}
	if got := r.actions(); got != "tls.authority_begin,tls.authority_switch,tls.authority_finish,tls.authority_remove" {
		t.Errorf("audit %s", got)
	}
	// A new replacement starts clean.
	if st, err = r.svc.Begin(r.ctx, r.by); err != nil || st.Removal != nil {
		t.Fatalf("begin after a removal: %+v %v", st.Removal, err)
	}
	is(t, errOf(r.svc.Remove(r.ctx, r.by)), ErrNoRemoval)
}

func TestStrandingAgentsIsDeliberate(t *testing.T) {
	r := newRig(t)
	oldFP := pki.FingerprintHex(r.served.DER())
	r.device("behind", []string{oldFP})
	if _, err := r.svc.Begin(r.ctx, r.by); err != nil {
		t.Fatal(err)
	}
	st, err := r.svc.Switch(r.ctx, r.by, true)
	if err != nil || st.Phase != pki.PhaseSwitched || st.Agents.Behind() != 1 {
		t.Fatalf("strand: %+v %v", st, err)
	}
}

func TestRollbackBeforeAndAfterTheSwitch(t *testing.T) {
	r := newRig(t)
	oldFP := pki.FingerprintHex(r.served.DER())
	if _, err := r.svc.Begin(r.ctx, r.by); err != nil {
		t.Fatal(err)
	}
	st, err := r.svc.Rollback(r.ctx, r.by)
	if err != nil || st.Phase != pki.PhaseNone || r.restarts != 0 {
		t.Fatalf("rollback before: %+v %v (%d restarts)", st, err, r.restarts)
	}
	if _, err := r.svc.Begin(r.ctx, r.by); err != nil {
		t.Fatal(err)
	}
	if _, err := r.svc.Switch(r.ctx, r.by, false); err != nil {
		t.Fatal(err)
	}
	st, err = r.svc.Rollback(r.ctx, r.by)
	if err != nil || st.Phase != pki.PhaseNone || r.restarts != 2 {
		t.Fatalf("rollback after: %+v %v (%d restarts)", st, err, r.restarts)
	}
	back, err := pki.Load(r.ctx, r.db, r.sealer)
	if err != nil || pki.FingerprintHex(back.DER()) != oldFP {
		t.Fatalf("the old authority is not served again: %v", err)
	}
	if got := r.actions(); !slices.Equal(strings.Split(got, ","), []string{"tls.authority_begin", "tls.authority_rollback", "tls.authority_begin", "tls.authority_switch", "tls.authority_rollback"}) {
		t.Errorf("audit %s", got)
	}
}

func TestNotAvailableWithoutTheOwnAuthority(t *testing.T) {
	s := New(Deps{})
	ctx := context.Background()
	is(t, errOf(s.Begin(ctx, audit.SystemActor("t"))), ErrUnavailable)
	is(t, errOf(s.Status(ctx)), ErrUnavailable)
	is(t, errOf(s.Rollback(ctx, audit.SystemActor("t"))), ErrUnavailable)
	is(t, s.Resend(ctx), ErrUnavailable)
	is(t, errOf(s.Remove(ctx, audit.SystemActor("t"))), ErrUnavailable)
	_ = time.Now
}

func errOf(_ Status, err error) error { return err }

func isCode(err error, code string) bool {
	var ae *apperr.Error
	return errors.As(err, &ae) && ae.Code == code
}
