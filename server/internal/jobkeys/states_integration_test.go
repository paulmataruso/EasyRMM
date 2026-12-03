//go:build integration

package jobkeys

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"testing"
	"time"

	"github.com/google/uuid"
)

func (f *fixture) setReport(device uuid.UUID, keys ...reported) {
	f.t.Helper()
	doc, _ := json.Marshal(keys)
	f.exec(`UPDATE devices SET job_keys_report = $2, job_keys_report_at = now() WHERE id = $1`, device, doc)
}

func TestDeviceStatesCountAndListByState(t *testing.T) {
	f := newFixture(t)
	k1 := f.ring.Newest()
	_, pub2 := f.addKey(2, true) // a planned key: a rotation is under way
	k2, _ := f.ring.ByPublic(pub2)
	stranger, _, _ := ed25519.GenerateKey(rand.Reader)

	older := f.device("older")
	moving := f.device("moving")
	f.device("silent")
	unknown := f.device("unknown")
	repin := f.device("repin")
	stuck := f.device("stuck")
	f.setReport(stuck, reported{Key: k1.Public, Generation: 1})
	f.exec(`INSERT INTO agent_updates (device_id, target_sha256, state, error) VALUES ($1, repeat('a', 64), 'failed', 'x')`, stuck)
	f.setReport(older, reported{Key: k1.Public, Generation: 1})
	f.setReport(moving, reported{Key: k1.Public, Generation: 1}, reported{Key: k2.Public, Generation: 2})
	f.setReport(unknown, reported{Key: k2.Public, Generation: 2}, reported{Key: stranger, Generation: 7})
	f.setReport(repin, reported{Key: stranger, Generation: 7})
	f.exec(`UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, moving)

	counts, rows, err := f.ring.DeviceStates(f.ctx, "", 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	want := map[DeviceState]int{StateOlder: 1, StateMoving: 1, StateNotReporting: 1, StateUnknown: 1, StateNeedsRepin: 1, StateCurrent: 0, StateCannotFollow: 1}
	for s, n := range want {
		if counts.Total[s] != n {
			t.Errorf("%s: %d devices, want %d", s, counts.Total[s], n)
		}
	}
	if counts.Offline[StateMoving] != 0 || counts.Offline[StateOlder] != 1 {
		t.Errorf("offline counts %+v", counts.Offline)
	}
	if len(rows) != 6 {
		t.Fatalf("%d rows", len(rows))
	}
	// Offline first, the online one last.
	if rows[len(rows)-1].ID != moving || !rows[len(rows)-1].Online {
		t.Errorf("the online device is not last: %+v", rows[len(rows)-1])
	}
	_, only, err := f.ring.DeviceStates(f.ctx, StateNeedsRepin, 10, 0)
	if err != nil || len(only) != 1 || only[0].ID != repin || only[0].Organization != "Acme" {
		t.Errorf("filtered %+v, %v", only, err)
	}
	if _, page, _ := f.ring.DeviceStates(f.ctx, "", 2, 5); len(page) != 1 {
		t.Errorf("a page past the end has %d rows", len(page))
	}

	// Finishing the rotation makes the newest key the target: the device that
	// trusts both is still moving, the one on the old key alone is older.
	f.advance(MinOverlap + time.Minute) // the key was made a moment after the clock started
	if _, err := f.ring.Finish(f.ctx, FinishInput{BackupTaken: true, By: HostBy()}); err != nil {
		t.Fatal(err)
	}
	counts, _, _ = f.ring.DeviceStates(f.ctx, "", 0, 0)
	if counts.Total[StateOlder] != 1 || counts.Total[StateMoving] != 1 {
		t.Errorf("after finish %+v", counts.Total)
	}
}

func TestRepinNamesTheKeyAndWhetherToForceIt(t *testing.T) {
	f := newFixture(t)
	k1 := f.ring.Newest()
	stranger, _, _ := ed25519.GenerateKey(rand.Reader)
	d := f.device("lost")
	f.setReport(d, reported{Key: stranger, Generation: 7})

	v, err := f.ring.Repin(f.ctx, d)
	if err != nil {
		t.Fatal(err)
	}
	if !v.Needed || v.State != StateNeedsRepin || v.Generation != 1 || v.Key != k1.Encoded() || !v.Force || len(v.Unknown) != 1 || len(v.Reasons) == 0 {
		t.Errorf("view %+v", v)
	}
	ok := f.device("fine")
	f.setReport(ok, reported{Key: k1.Public, Generation: 1})
	if v, _ := f.ring.Repin(f.ctx, ok); v.Needed || v.Force || v.State != StateCurrent {
		t.Errorf("a current device: %+v", v)
	}
	if _, err := f.ring.Repin(f.ctx, uuid.New()); err == nil {
		t.Error("a device that does not exist")
	}
}
