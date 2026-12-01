//go:build integration

package jobs

import (
	"strconv"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestADevicesScriptRunsPageNewestFirstAndScopeOutputSizes(t *testing.T) {
	f := newFixture(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	sc, err := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "Noisy", Shell: "sh", Body: "echo hi"})
	if err != nil {
		t.Fatal(err)
	}
	pc, other := f.device(f.hq, "HQ", "linux"), f.device(f.branch, "BR", "linux")
	var runs []uuid.UUID
	for i := range 5 {
		j, err := f.svc.CreateJob(f.ctx, super, JobInput{ScriptID: sc.ID, DeviceIDs: []uuid.UUID{pc, other}, Args: []string{argMarker}})
		if err != nil {
			t.Fatal(err)
		}
		r := f.runOn(j, pc)
		f.finish(pc, r, outMarker+strconv.Itoa(i)+"\n", "")
		f.finish(other, f.runOn(j, other), "x", "")
		runs = append(runs, r)
	}

	// Newest first, two to a page, none twice, and none from another device.
	var seen []uuid.UUID
	cursor := ""
	for pages := 0; ; pages++ {
		page, err := f.svc.ListDeviceScriptRuns(f.ctx, super, pc, cursor, 2)
		if err != nil {
			t.Fatal(err)
		}
		if pages > 3 {
			t.Fatal("the list does not end")
		}
		for _, it := range page.Items {
			if it.DeviceID != pc || it.StartedBy != "super@example.com" || it.ScriptName != "Noisy" || it.ExitCode == nil {
				t.Errorf("run %+v", it)
			}
			seen = append(seen, it.ID)
		}
		if page.NextCursor == "" {
			if len(page.Items) != 1 {
				t.Errorf("the last page holds %d", len(page.Items))
			}
			break
		}
		cursor = page.NextCursor
	}
	if len(seen) != 5 {
		t.Fatalf("saw %d runs", len(seen))
	}
	for i, id := range seen {
		if id != runs[len(runs)-1-i] {
			t.Errorf("position %d is %s, want the %dth newest", i, id, i+1)
		}
	}

	// The list carries sizes, never output.
	page, _ := f.svc.ListDeviceScriptRuns(f.ctx, super, pc, "", 0)
	if len(page.Items) != 5 || !page.Items[0].CanViewOutput || page.Items[0].StdoutBytes != len(outMarker)+2 {
		t.Errorf("first page %+v", page.Items[0].RunDetail)
	}
	noMarker(t, "list", page)

	// A read-only caller sees the runs but no sizes, and no output state.
	ro := f.user("ro@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	page, err = f.svc.ListDeviceScriptRuns(f.ctx, ro, pc, "", 0)
	if err != nil || len(page.Items) != 5 {
		t.Fatalf("read-only: %v %v", page, err)
	}
	if it := page.Items[0]; it.CanViewOutput || it.OutputState != nil || it.CanRemoveOutput {
		t.Errorf("read-only sees %+v", it.RunDetail)
	}
	m := keys(t, page.Items[0])
	for _, k := range []string{"stdoutBytes", "stderrBytes", "outputRemovedAt"} {
		if _, ok := m[k]; ok {
			t.Errorf("read-only list carries %s", k)
		}
	}

	// Someone with no part of the device's site sees nothing.
	out := f.user("globex@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	if page, err = f.svc.ListDeviceScriptRuns(f.ctx, out, pc, "", 0); err != nil || len(page.Items) != 0 || page.NextCursor != "" {
		t.Errorf("another organization: %+v %v", page, err)
	}

	// A bad cursor is refused in plain words.
	_, err = f.svc.ListDeviceScriptRuns(f.ctx, super, pc, "not-a-cursor", 0)
	wantKind(t, "bad cursor", err, apperr.KindInvalid, "")
}

func TestScriptOutputOverTheCapIsCutAndMarked(t *testing.T) {
	f := newFixture(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	sc, _ := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "Big", Shell: "sh", Body: "x"})
	pc := f.device(f.hq, "HQ", "linux")
	job, err := f.svc.CreateJob(f.ctx, super, JobInput{ScriptID: sc.ID, DeviceIDs: []uuid.UUID{pc}})
	if err != nil {
		t.Fatal(err)
	}
	run := f.runOn(job, pc)
	// Under the cap, more than an old server kept: all of it is stored.
	big := strings.Repeat("0123456789abcdef", 100<<10) // 1.6 MiB
	f.finish(pc, run, big, strings.Repeat("e", agentproto.MaxStreamBytes+50))
	out, err := f.svc.ReadOutput(f.ctx, super, run)
	if err != nil {
		t.Fatal(err)
	}
	if out.Stdout != big || out.StdoutTruncated {
		t.Errorf("stdout %d bytes, cut %v", len(out.Stdout), out.StdoutTruncated)
	}
	if len(out.Stderr) != agentproto.MaxStreamBytes || !out.StderrTruncated {
		t.Errorf("stderr %d bytes, cut %v", len(out.Stderr), out.StderrTruncated)
	}
}
