//go:build integration

package agents

import (
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

type skewRow struct {
	refusals int64
	first    time.Time
	last     time.Time
	seconds  int32
}

func (f *fixture) skewOf(device uuid.UUID) *skewRow {
	f.t.Helper()
	var r skewRow
	err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT refusals, first_at, last_at, last_skew_seconds FROM device_clock_skew WHERE device_id = $1`, device).
			Scan(&r.refusals, &r.first, &r.last, &r.seconds)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		f.t.Fatal(err)
	}
	return &r
}

// A request refused for its clock is counted for its device, with the skew seen, only when its signature verifies.
func TestRecordClockSkew(t *testing.T) {
	f := newFixture(t)
	d, key := f.enroll(f.hq, "pc-1")
	now := time.Now()
	f.svc.now = func() time.Time { return now }
	body := []byte(`{}`)
	sign := func(k ed25519.PrivateKey, at time.Time) string {
		h, err := agentproto.Sign(k, d.ID.String(), "POST", agentproto.PathHeartbeat, body, at)
		if err != nil {
			t.Fatal(err)
		}
		return h
	}

	// The clock is two hours behind: refused by BeginSigned, then recorded.
	behind := sign(key, now.Add(-2*time.Hour))
	if _, err := f.svc.Authenticate(f.ctx, behind, "POST", agentproto.PathHeartbeat, body); !errors.Is(err, ErrClockSkew) {
		t.Fatalf("authenticate: %v", err)
	}
	if err := f.svc.RecordClockSkew(f.ctx, behind, "POST", agentproto.PathHeartbeat, body); err != nil {
		t.Fatal(err)
	}
	r := f.skewOf(d.ID)
	if r == nil || r.refusals != 1 || r.seconds > -7199 || r.seconds < -7201 || !r.first.Equal(r.last) {
		t.Fatalf("first record: %+v", r)
	}

	// Again, a little later and now ahead: the count grows, the last skew is the latest.
	now = now.Add(30 * time.Second)
	if err := f.svc.RecordClockSkew(f.ctx, sign(key, now.Add(time.Hour)), "POST", agentproto.PathHeartbeat, body); err != nil {
		t.Fatal(err)
	}
	if r := f.skewOf(d.ID); r.refusals != 2 || r.seconds < 3598 || r.seconds > 3600 || !r.last.After(r.first) {
		t.Fatalf("second record: %+v", r)
	}

	// A request signed with some other key, or whose body is not the signed one, changes nothing.
	_, other, _ := ed25519.GenerateKey(rand.Reader)
	if err := f.svc.RecordClockSkew(f.ctx, sign(other, now.Add(time.Hour)), "POST", agentproto.PathHeartbeat, body); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.RecordClockSkew(f.ctx, sign(key, now.Add(time.Hour)), "POST", agentproto.PathHeartbeat, []byte(`{"x":1}`)); err != nil {
		t.Fatal(err)
	}
	if r := f.skewOf(d.ID); r.refusals != 2 {
		t.Fatalf("an unverified request counted: %+v", r)
	}
	// Nor does a header that names no device, or none at all.
	h, _ := agentproto.Sign(key, uuid.NewString(), "POST", agentproto.PathHeartbeat, body, now.Add(time.Hour))
	for _, bad := range []string{h, "", "garbage"} {
		if err := f.svc.RecordClockSkew(f.ctx, bad, "POST", agentproto.PathHeartbeat, body); err != nil {
			t.Fatal(err)
		}
	}
	if n := f.count(`SELECT count(*) FROM device_clock_skew`); n != 1 {
		t.Fatalf("%d rows", n)
	}

	// After a quiet hour the next refusal starts a new count.
	now = now.Add(SkewQuiet + time.Minute)
	if err := f.svc.RecordClockSkew(f.ctx, sign(key, now.Add(-time.Hour)), "POST", agentproto.PathHeartbeat, body); err != nil {
		t.Fatal(err)
	}
	if r := f.skewOf(d.ID); r.refusals != 1 || r.seconds > -3599 || r.seconds < -3601 || !r.first.Equal(r.last) {
		t.Fatalf("a new run: %+v", r)
	}
}

func TestClampSeconds(t *testing.T) {
	if clampSeconds(90*time.Second) != 90 || clampSeconds(-time.Hour) != -3600 {
		t.Error("plain values")
	}
	if clampSeconds(time.Duration(1<<62)) != 1<<30 || clampSeconds(-time.Duration(1<<62)) != -(1<<30) {
		t.Error("the extremes are not held")
	}
}
