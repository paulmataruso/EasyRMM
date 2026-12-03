//go:build integration

package remote

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"strings"
	"sync"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type keyHolder struct {
	mu  sync.Mutex
	key []byte
}

func (k *keyHolder) SetLoginKey(b []byte) { k.mu.Lock(); k.key = b; k.mu.Unlock() }
func (k *keyHolder) get() []byte          { k.mu.Lock(); defer k.mu.Unlock(); return k.key }

type rekeyRig struct {
	r         *Replacer
	holder    *keyHolder
	written   []*Secrets
	failWrite bool
	connected bool
	db        *database.DB
	sealer    *secrets.Sealer
	first     *Secrets
	by        audit.Actor
}

func newRekeyRig(t *testing.T) *rekeyRig {
	t.Helper()
	inst := testdb.New(t)
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, _ := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	first, err := LoadSecrets(context.Background(), inst.DB, sealer)
	if err != nil {
		t.Fatal(err)
	}
	g := &rekeyRig{holder: &keyHolder{key: first.LoginKey}, db: inst.DB, sealer: sealer, first: first, connected: true, by: audit.SystemActor("test")}
	g.r = NewReplacer(RekeyOptions{
		DB: inst.DB, Sealer: sealer, Audit: audit.New(inst.DB, nil), Current: first,
		Connected: func() bool { return g.connected },
		Users:     []KeyUser{g.holder},
		Write: func(s *Secrets) error {
			if g.failWrite {
				return errors.New("read-only file system")
			}
			g.written = append(g.written, s)
			return nil
		},
	})
	return g
}

func (g *rekeyRig) stored(t *testing.T) *Secrets {
	t.Helper()
	var s *Secrets
	if err := g.db.ReadTx(context.Background(), database.System, func(tx pgx.Tx) error {
		var err error
		s, err = loadCurrent(context.Background(), tx, g.sealer)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	return s
}

func (g *rekeyRig) actions(t *testing.T) []string {
	t.Helper()
	var out []string
	if err := g.db.ReadTx(context.Background(), database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(context.Background(), `SELECT action FROM audit_log WHERE action LIKE 'remote.keys_%' ORDER BY id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var a string
			if err := rows.Scan(&a); err != nil {
				return err
			}
			out = append(out, a)
		}
		return rows.Err()
	}); err != nil {
		t.Fatal(err)
	}
	return out
}

func wantCode(t *testing.T, err error, want *apperr.Error) {
	t.Helper()
	if !errors.Is(err, want) {
		t.Fatalf("error %v, want %v", err, want)
	}
}

func TestReplaceMeshKeysThenFinish(t *testing.T) {
	g := newRekeyRig(t)
	ctx := context.Background()
	if err := g.r.Replace(ctx, g.by); err != nil {
		t.Fatal(err)
	}
	now := g.stored(t)
	if bytes.Equal(now.LoginKey, g.first.LoginKey) || now.SessionKey == g.first.SessionKey {
		t.Fatal("the keys were not replaced")
	}
	if !bytes.Equal(g.holder.get(), now.LoginKey) {
		t.Error("the running server did not follow")
	}
	if len(g.written) != 1 || !bytes.Equal(g.written[0].LoginKey, now.LoginKey) {
		t.Errorf("configuration written %d times", len(g.written))
	}
	st, err := g.r.Status(ctx)
	if err != nil || !st.Pending || st.ReplacedAt == nil {
		t.Fatalf("status %+v, %v", st, err)
	}
	// The old keys are kept sealed, never in the clear.
	var raw string
	_ = g.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT value::text FROM settings WHERE key = $1`, PreviousSetting).Scan(&raw)
	})
	if raw == "" || strings.Contains(raw, g.first.SessionKey) {
		t.Errorf("previous keys: %q", raw)
	}
	// A second replacement while one waits would lose the keys a rollback needs.
	wantCode(t, g.r.Replace(ctx, g.by), ErrRekeyPending)

	// Finishing needs MeshCentral to have accepted the keys.
	g.connected = false
	wantCode(t, g.r.Finish(ctx, g.by), ErrRekeyNotWorking)
	g.connected = true
	if err := g.r.Finish(ctx, g.by); err != nil {
		t.Fatal(err)
	}
	wantCode(t, g.r.Finish(ctx, g.by), ErrRekeyNone)
	wantCode(t, g.r.Rollback(ctx, g.by), ErrRekeyNone)
	if st, _ := g.r.Status(ctx); st.Pending {
		t.Error("still pending after finish")
	}
	// The old keys are gone from the database for good.
	_ = g.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*)::text FROM settings WHERE key = $1`, PreviousSetting).Scan(&raw)
	})
	if raw != "0" {
		t.Error("the previous keys were kept")
	}
	if got := strings.Join(g.actions(t), ","); got != "remote.keys_replace,remote.keys_finish" {
		t.Errorf("audit %s", got)
	}
	// And a new replacement is possible again.
	if err := g.r.Replace(ctx, g.by); err != nil {
		t.Fatal(err)
	}
}

func TestRollbackPutsTheOldKeysBack(t *testing.T) {
	g := newRekeyRig(t)
	ctx := context.Background()
	if err := g.r.Replace(ctx, g.by); err != nil {
		t.Fatal(err)
	}
	if err := g.r.Rollback(ctx, g.by); err != nil {
		t.Fatal(err)
	}
	back := g.stored(t)
	if !bytes.Equal(back.LoginKey, g.first.LoginKey) || back.SessionKey != g.first.SessionKey {
		t.Fatal("the old keys are not back")
	}
	if !bytes.Equal(g.holder.get(), g.first.LoginKey) {
		t.Error("the running server did not follow the rollback")
	}
	if got := strings.Join(g.actions(t), ","); got != "remote.keys_replace,remote.keys_rollback" {
		t.Errorf("audit %s", got)
	}
	if st, _ := g.r.Status(ctx); st.Pending {
		t.Error("still pending after the rollback")
	}
}

func TestAWriteThatFailsLeavesTheKeysSavedAndApplyRetries(t *testing.T) {
	g := newRekeyRig(t)
	ctx := context.Background()
	g.failWrite = true
	wantCode(t, g.r.Replace(ctx, g.by), ErrRekeyNotApplied)
	saved := g.stored(t)
	if bytes.Equal(saved.LoginKey, g.first.LoginKey) {
		t.Fatal("the new keys were not saved")
	}
	if !bytes.Equal(g.holder.get(), g.first.LoginKey) {
		t.Error("the server followed keys MeshCentral does not have yet")
	}
	// Retrying Replace is refused, so the previous keys survive; Apply finishes.
	wantCode(t, g.r.Replace(ctx, g.by), ErrRekeyPending)
	g.failWrite = false
	if err := g.r.Apply(ctx); err != nil {
		t.Fatal(err)
	}
	if err := g.r.Apply(ctx); err != nil {
		t.Fatalf("applying twice: %v", err)
	}
	if !bytes.Equal(g.holder.get(), saved.LoginKey) || len(g.written) != 2 {
		t.Errorf("after apply: followed %v, wrote %d times", bytes.Equal(g.holder.get(), saved.LoginKey), len(g.written))
	}
}

func TestSyncFollowsAReplacementAnotherServerMade(t *testing.T) {
	g := newRekeyRig(t)
	ctx := context.Background()
	if err := g.r.Sync(ctx); err != nil || len(g.written) != 0 {
		t.Fatalf("nothing changed, but sync wrote %d times (%v)", len(g.written), err)
	}
	other := NewReplacer(RekeyOptions{DB: g.db, Sealer: g.sealer, Audit: audit.New(g.db, nil), Current: g.first, Users: nil})
	if err := other.Replace(ctx, g.by); err != nil {
		t.Fatal(err)
	}
	if err := g.r.Sync(ctx); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(g.holder.get(), g.stored(t).LoginKey) || len(g.written) != 1 {
		t.Error("this server did not follow the other's replacement")
	}
	if err := g.r.Sync(ctx); err != nil || len(g.written) != 1 {
		t.Errorf("sync again wrote %d times (%v)", len(g.written), err)
	}
}
