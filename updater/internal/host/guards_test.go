package host

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/updater/internal/release"
)

func gen(v int64) *int64 { return &v }

func TestRefusalsCompareTheBackupWithTheLiveValues(t *testing.T) {
	backup := Guards{JobKey: gen(5), Move: gen(0), Authority: gen(0)}
	for name, c := range map[string]struct {
		backup, live Guards
		want         int
	}{
		"nothing changed":        {backup, Guards{JobKey: gen(5), Move: gen(0), Authority: gen(0)}, 0},
		"a floor below":          {backup, Guards{JobKey: gen(4), Move: gen(0), Authority: gen(0)}, 0},
		"a newer job key":        {backup, Guards{JobKey: gen(6), Move: gen(0), Authority: gen(0)}, 1},
		"a name move":            {backup, Guards{JobKey: gen(5), Move: gen(9), Authority: gen(0)}, 1},
		"a new authority":        {backup, Guards{JobKey: gen(5), Move: gen(0), Authority: gen(7)}, 1},
		"all three":              {backup, Guards{JobKey: gen(6), Move: gen(9), Authority: gen(7)}, 3},
		"no record, baseline":    {Guards{}, Guards{JobKey: gen(1), Move: gen(0), Authority: gen(0)}, 0},
		"no record, a rotation":  {Guards{}, Guards{JobKey: gen(2), Move: gen(0), Authority: gen(0)}, 1},
		"live cannot be read":    {backup, Guards{JobKey: gen(5), Move: gen(0)}, 1},
		"unknown and a new name": {Guards{JobKey: gen(1)}, Guards{JobKey: gen(1), Move: gen(3), Authority: gen(0)}, 1},
	} {
		if got := c.backup.Refusals(c.live); len(got) != c.want {
			t.Errorf("%s: %d refusals %v, want %d", name, len(got), got, c.want)
		}
	}
}

// upgraded is a host that upgraded while the database said recorded, and
// then lets the hours pass.
func upgraded(t *testing.T, recorded string) *testHost {
	t.Helper()
	h := newTestHost(t, "v1.0.0", release.ChannelStable)
	h.docker.guards = recorded
	h.offer("v1.1.0", nil)
	if err := h.upgrade(Request{}); err != nil {
		t.Fatal(err)
	}
	h.now = h.now.Add(2 * time.Hour)
	return h
}

func TestBackupRecordsTheGuardsAndTheStatusCarriesThem(t *testing.T) {
	h := upgraded(t, "5|2|7")
	st := h.state()
	if st.Rollback == nil || st.Rollback.Guards == nil || *st.Rollback.Guards.JobKey != 5 || *st.Rollback.Guards.Move != 2 || *st.Rollback.Guards.Authority != 7 {
		t.Fatalf("the rollback point: %+v", st.Rollback)
	}
	b, err := openBackup(st.Rollback.Backup)
	if err != nil || b.Meta.Guards == nil || *b.Meta.Guards.JobKey != 5 {
		t.Fatalf("the backup's record: %+v %v", b, err)
	}
	s, err := h.statusDir().read()
	if err != nil || s.Rollback == nil || s.Rollback.Guards == nil || *s.Rollback.Guards.Authority != 7 {
		t.Fatalf("status: %+v %v", s, err)
	}
}

func TestRollbackIsRefusedWhenAgentsMovedSinceTheBackup(t *testing.T) {
	ctx := context.Background()
	for name, live := range map[string]string{
		"a job key cut-over":    "6|0|0",
		"a name move":           "5|3|0",
		"a new authority":       "5|0|9",
		"all of them together":  "9|3|9",
		"a floor above the old": "7|0|0",
	} {
		h := upgraded(t, "5|0|0")
		h.docker.guards = live
		plan, err := h.u.PlanRollback(ctx, false)
		if err != nil || len(plan.Refusals) == 0 {
			t.Fatalf("%s: the plan says %+v, %v", name, plan, err)
		}
		stops := h.docker.called("compose stop")
		err = h.u.Rollback(ctx, "root on the host", false, false)
		if err == nil || !strings.Contains(err.Error(), "would strand agents") || !strings.Contains(err.Error(), "--strand-agents") {
			t.Fatalf("%s: %v", name, err)
		}
		// Nothing was stopped, restored or left held, and the rollback is still on offer.
		st := h.state()
		if h.docker.called("compose stop") != stops || st.Running != "v1.1.0" || st.Rollback == nil || h.statusDir().Held() ||
			h.docker.running["server"] != h.deploy("v1.1.0") {
			t.Errorf("%s: stops %d, state %+v, held %v, running %v", name, h.docker.called("compose stop")-stops, st, h.statusDir().Held(), h.docker.running)
		}
	}
}

func TestRollbackGoesAheadWithNoChangeAndWithTheOverride(t *testing.T) {
	ctx := context.Background()
	h := upgraded(t, "5|0|0")
	if plan, err := h.u.PlanRollback(ctx, false); err != nil || len(plan.Refusals) != 0 {
		t.Fatalf("nothing moved, yet the plan says %+v, %v", plan, err)
	}
	// Strand-agents rolls back despite the refusals and records them.
	h = upgraded(t, "5|0|0")
	h.docker.guards = "6|0|0"
	if err := h.u.Rollback(ctx, "root on the host", false, true); err != nil {
		t.Fatal(err)
	}
	if st := h.state(); st.Running != "v1.0.0" || st.Attempt.Result != ResultRolledBack {
		t.Errorf("state %+v", st)
	}
	found := false
	for _, vars := range h.docker.vars {
		if strings.Contains(vars["details"], "stranding agents on purpose") && strings.Contains(vars["details"], "signing key") {
			found = true
		}
	}
	if !found {
		t.Error("the rollback record does not name what it stranded")
	}
}

func TestRollbackGuardsTreatWhatCannotBeReadAsUnknown(t *testing.T) {
	ctx := context.Background()
	// The database cannot be asked before the rollback: refused.
	h := upgraded(t, "5|0|0")
	h.docker.guardsErr = errors.New("connection refused")
	if err := h.u.Rollback(ctx, "x", false, false); err == nil || !strings.Contains(err.Error(), "cannot be asked") || h.state().Running != "v1.1.0" {
		t.Errorf("an unreadable database: %v", err)
	}
	// A backup that could not record the values: a database in which nothing
	// happened still rolls back, one that moved agents does not.
	h = newTestHost(t, "v1.0.0", release.ChannelStable)
	h.docker.guardsErr = errors.New("psql failed")
	h.offer("v1.1.0", nil)
	if err := h.upgrade(Request{}); err != nil {
		t.Fatal(err)
	}
	h.docker.guardsErr = nil
	h.now = h.now.Add(time.Hour)
	h.docker.guards = "2|0|0"
	if err := h.u.Rollback(ctx, "x", false, false); err == nil || !strings.Contains(err.Error(), "does not record") {
		t.Errorf("an unknown record and a changed ring: %v", err)
	}
	h.docker.guards = "1|0|0"
	if err := h.u.Rollback(ctx, "x", false, false); err != nil {
		t.Errorf("an unknown record and nothing changed: %v", err)
	}
}
