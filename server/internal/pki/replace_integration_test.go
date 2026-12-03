//go:build integration

package pki

import (
	"context"
	"errors"
	"net"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

func replaceRig(t *testing.T) (*testdb.Instance, *secrets.Sealer, func(func(pgx.Tx) error) error) {
	t.Helper()
	inst := testdb.New(t)
	sealer, err := secrets.NewSealer(key(t, "k1"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Load(context.Background(), inst.DB, sealer); err != nil {
		t.Fatal(err)
	}
	in := func(fn func(pgx.Tx) error) error { return inst.DB.InTx(context.Background(), database.System, fn) }
	return inst, sealer, in
}

func TestReplaceTheAuthorityBeginSwitchFinish(t *testing.T) {
	inst, sealer, in := replaceRig(t)
	ctx := context.Background()
	old, _ := Load(ctx, inst.DB, sealer)
	now := time.Now()

	var begun Info
	if err := in(func(tx pgx.Tx) (err error) { begun, err = Begin(ctx, tx, sealer, now); return }); err != nil {
		t.Fatal(err)
	}
	if begun.Phase != PhaseBoth || begun.Pending == "" || begun.Pending == FingerprintHex(old.DER()) {
		t.Fatalf("begin: %+v", begun)
	}
	// Nothing served changed, and a second Begin is refused.
	if again, _ := Load(ctx, inst.DB, sealer); again.Fingerprint() != old.Fingerprint() {
		t.Error("beginning changed the authority that is served")
	}
	if err := in(func(tx pgx.Tx) error { _, err := Begin(ctx, tx, sealer, now); return err }); !errors.Is(err, ErrReplacementPending) {
		t.Fatalf("begin twice: %v", err)
	}
	// Finish before the switch is refused: the old authority is still served.
	if err := in(func(tx pgx.Tx) error { _, err := Finish(ctx, tx, sealer); return err }); !errors.Is(err, ErrNotSwitched) {
		t.Fatalf("finish early: %v", err)
	}

	// The pending authority issues the certificate agents are asked to verify.
	var pending *Authority
	if err := in(func(tx pgx.Tx) (err error) { pending, err = Pending(ctx, tx, sealer); return }); err != nil {
		t.Fatal(err)
	}
	names, ips := old.Addresses()
	if err := old.SetAddresses(ctx, []string{"rmm.example.com"}, []net.IP{net.ParseIP("10.0.0.5")}); err != nil {
		t.Fatal(err)
	}
	names, ips = old.Addresses()
	if err := pending.SetAddresses(ctx, names, ips); err != nil {
		t.Fatal(err)
	}
	leaf, err := pending.Certificate()
	if err != nil || len(leaf.Certificate) != 2 || FingerprintHex(leaf.Certificate[1]) != begun.Pending {
		t.Fatalf("the pending authority's chain: %v", err)
	}
	if pending.Pin() == old.Pin() {
		t.Error("the new authority has the old server key")
	}

	var gen int64
	readGen := func() int64 {
		t.Helper()
		_ = inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) { gen, err = Generation(ctx, tx); return })
		return gen
	}
	if readGen() != 0 {
		t.Fatalf("a generation before any switch: %d", gen)
	}
	var sw Info
	if err := in(func(tx pgx.Tx) (err error) { sw, err = Switch(ctx, tx, sealer, now); return }); err != nil {
		t.Fatal(err)
	}
	// The switch is counted, by the clock and never backwards.
	if g := readGen(); g != now.UnixMilli() {
		t.Fatalf("generation after the switch: %d, want %d", g, now.UnixMilli())
	}
	if sw.Phase != PhaseSwitched || sw.Served != begun.Pending || sw.Retired != FingerprintHex(old.DER()) {
		t.Fatalf("switch: %+v", sw)
	}
	if err := in(func(tx pgx.Tx) error { _, err := Switch(ctx, tx, sealer, now); return err }); !errors.Is(err, ErrAlreadySwitched) {
		t.Fatalf("switch twice: %v", err)
	}
	// The next start serves the new authority.
	next, err := Load(ctx, inst.DB, sealer)
	if err != nil || FingerprintHex(next.DER()) != begun.Pending || next.Pin() != pending.Pin() {
		t.Fatalf("after the switch: %v", err)
	}

	if err := in(func(tx pgx.Tx) error { _, err := Finish(ctx, tx, sealer); return err }); err != nil {
		t.Fatal(err)
	}
	if err := in(func(tx pgx.Tx) error { _, err := Finish(ctx, tx, sealer); return err }); !errors.Is(err, ErrNoReplacement) {
		t.Fatalf("finish twice: %v", err)
	}
	var left int
	_ = inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM settings WHERE key IN ($1, $2)`, pendingSetting, retiredSetting).Scan(&left)
	})
	if left != 0 {
		t.Error("the old authority's key is still stored")
	}
}

func TestRollbackBeforeAndAfterTheSwitch(t *testing.T) {
	inst, sealer, in := replaceRig(t)
	ctx := context.Background()
	old, _ := Load(ctx, inst.DB, sealer)
	now := time.Now()

	if err := in(func(tx pgx.Tx) error { _, err := Rollback(ctx, tx, sealer, now); return err }); !errors.Is(err, ErrNoReplacement) {
		t.Fatalf("rollback with nothing: %v", err)
	}
	// Before the switch: the pending authority is dropped.
	_ = in(func(tx pgx.Tx) error { _, err := Begin(ctx, tx, sealer, now); return err })
	var got Info
	if err := in(func(tx pgx.Tx) (err error) { got, err = Rollback(ctx, tx, sealer, now); return }); err != nil || got.Phase != PhaseNone {
		t.Fatalf("rollback before: %+v %v", got, err)
	}
	// After the switch: the old authority is served again.
	_ = in(func(tx pgx.Tx) error { _, err := Begin(ctx, tx, sealer, now); return err })
	_ = in(func(tx pgx.Tx) error { _, err := Switch(ctx, tx, sealer, now); return err })
	if cur, _ := Load(ctx, inst.DB, sealer); cur.Fingerprint() == old.Fingerprint() {
		t.Fatal("the switch served the old authority")
	}
	if err := in(func(tx pgx.Tx) (err error) { got, err = Rollback(ctx, tx, sealer, now); return }); err != nil || got.Phase != PhaseNone || got.Served != FingerprintHex(old.DER()) {
		t.Fatalf("rollback after: %+v %v", got, err)
	}
	back, err := Load(ctx, inst.DB, sealer)
	if err != nil || back.Fingerprint() != old.Fingerprint() || back.Pin() != old.Pin() {
		t.Fatalf("the old authority is not back: %v", err)
	}
	var info Info
	if err := in(func(tx pgx.Tx) (err error) { info, err = Inspect(ctx, tx, sealer); return }); err != nil || info.Phase != PhaseNone {
		t.Fatalf("inspect: %+v %v", info, err)
	}
	// And a new replacement can begin.
	if err := in(func(tx pgx.Tx) error { _, err := Begin(ctx, tx, sealer, now); return err }); err != nil {
		t.Fatal(err)
	}
	if err := in(func(tx pgx.Tx) error { _, err := Pending(ctx, tx, sealer); return err }); err != nil {
		t.Fatal(err)
	}
}

func TestPendingWithoutAReplacementIsRefused(t *testing.T) {
	_, sealer, in := replaceRig(t)
	if err := in(func(tx pgx.Tx) error { _, err := Pending(context.Background(), tx, sealer); return err }); !errors.Is(err, ErrNoReplacement) {
		t.Fatalf("%v", err)
	}
}
