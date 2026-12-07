//go:build integration

package changes

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The agent is down across the deadline (the host puts the change back by itself) and comes back: its record settles on the
// agent's first check-in, not at the next timer read, and it never reaches the unknown fallback.
func TestAgentDownAcrossTheDeadlineThenReturns(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	d := f.device(f.hq, "HQ-1")
	op := uuid.New()
	j, err := f.apply(admin, d, "linux_ssh", op, nil)
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, j, d, "state=armed")
	statusJobs := func() string { return f.str(`SELECT count(*)::text FROM jobs WHERE script_name = 'change status'`) }

	// Not yet due: a check-in changes nothing.
	f.svc.AgentReturned(f.ctx, d)
	f.svc.Process(f.ctx)
	if n := statusJobs(); n != "0" {
		t.Fatalf("%s status reads before the deadline", n)
	}

	// The deadline passed while the agent was away; the next timer read is minutes away.
	f.exec(`UPDATE device_changes SET armed_at = now() - interval '9 minutes', host_deadline = now() - interval '4 minutes',
		next_check_at = now() + interval '4 minutes' WHERE id = $1`, op)
	f.svc.Process(f.ctx)
	if n := statusJobs(); n != "0" {
		t.Fatalf("%s status reads before the next timer read", n)
	}
	if got := f.status(op); got != StatusArmed {
		t.Fatalf("status %s while the agent is away", got)
	}

	// The agent checks in: the read is sent now.
	f.svc.AgentReturned(f.ctx, d)
	f.svc.Process(f.ctx)
	if n := statusJobs(); n != "1" {
		t.Fatalf("%s status reads after the agent returned", n)
	}
	// A second check-in does not send another before the first is answered.
	f.svc.AgentReturned(f.ctx, d)
	f.svc.Process(f.ctx)
	if n := statusJobs(); n != "1" {
		t.Fatalf("%s status reads after a second check-in", n)
	}

	// The host's answer settles the record, well inside the grace period, and the computer takes a new change.
	sj := uuid.MustParse(f.str(`SELECT id::text FROM jobs WHERE script_name = 'change status'`))
	f.finish(access.System("t"), &jobs.Job{ID: sj}, d, "state=reverted")
	if got := f.status(op); got != StatusReverted {
		t.Fatalf("status %s after the agent answered", got)
	}
	if _, err := f.apply(admin, d, "linux_ssh", uuid.New(), nil); err != nil {
		t.Fatalf("a settled change still blocks: %v", err)
	}
}
