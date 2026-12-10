//go:build integration

package capture

import (
	"errors"
	"os"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestStartNeedsAnAgentThatCaptures(t *testing.T) {
	f := newFixture(t)
	admin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	old := f.device(f.hq, "HQ-OLD", "linux")
	f.exec(`UPDATE devices SET agent_accepts = $2 WHERE id = $1`, old, []string{agentproto.CapJobParams, agentproto.CapJobNative})
	in := StartInput{InterfaceID: "eth0", DurationSeconds: 60, MaxBytes: agentproto.CaptureMinBytes}
	if _, err := f.svc.Start(f.ctx, admin, old, in); err == nil {
		t.Fatal("an agent that cannot capture was asked to")
	}
	// Nothing is left running: the row says why it failed, and a computer that was fixed can start again.
	list, _ := f.svc.List(f.ctx, admin, old)
	if len(list) != 1 || list[0].State != StateFailed || list[0].Error == "" {
		t.Fatalf("%+v", list)
	}
	if f.auditCount(AuditFailed) != 1 {
		t.Fatal("the failure was not recorded")
	}
	f.exec(`UPDATE devices SET agent_accepts = $2 WHERE id = $1`, old, []string{agentproto.CapJobParams, agentproto.CapJobNative, agentproto.CapCapture})
	if _, err := f.svc.Start(f.ctx, admin, old, in); err != nil {
		t.Fatal(err)
	}
	// A computer that is neither Linux nor Windows cannot capture.
	mac := f.device(f.hq, "HQ-MAC", "macos")
	if _, err := f.svc.Start(f.ctx, admin, mac, StartInput{InterfaceID: "en0"}); err == nil {
		t.Fatal("a Mac was asked to capture")
	}
	if _, err := f.svc.RefreshInterfaces(f.ctx, admin, mac); err == nil {
		t.Fatal("a Mac was asked for its interfaces")
	}
}

func TestStopAndTheFilesOfCaptures(t *testing.T) {
	f := newFixture(t)
	admin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	c, err := f.svc.Start(f.ctx, admin, lnx, StartInput{InterfaceID: "eth0", DurationSeconds: 60, MaxBytes: agentproto.CaptureMinBytes})
	if err != nil {
		t.Fatal(err)
	}
	// A capture that is not finished is not opened, and not asked to stop twice.
	if _, err := f.svc.Authorize(f.ctx, admin, c.ID); !errors.Is(err, apperr.Conflict("capture_not_ready", "")) {
		t.Fatalf("%v", err)
	}
	if _, err := f.svc.Stop(f.ctx, admin, c.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Stop(f.ctx, admin, c.ID); !errors.Is(err, apperr.Conflict("capture_not_running", "")) {
		t.Fatalf("%v", err)
	}
	if _, err := f.svc.Stop(f.ctx, admin, uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("%v", err)
	}
	// A file whose capture is gone is removed by the sweep once it is an hour old; a younger one is left.
	orphan, young := uuid.New(), uuid.New()
	for _, id := range []uuid.UUID{orphan, young} {
		if err := os.WriteFile(f.svc.partPath(id), []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	past := time.Now().Add(-2 * time.Hour)
	if err := os.Chtimes(f.svc.partPath(orphan), past, past); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.Sweep(f.ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(f.svc.partPath(orphan)); !os.IsNotExist(err) {
		t.Fatal("an orphan file was kept")
	}
	if _, err := os.Stat(f.svc.partPath(young)); err != nil {
		t.Fatal("a young file was removed")
	}
	// A ready capture whose file is gone from the disk is reported, not a crash.
	if err := f.svc.AgentChunk(f.ctx, lnx, c.ID, 0, gz(t, []byte("abc"))); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.AgentDone(f.ctx, lnx, c.ID, agentproto.CaptureDone{Size: 3, SHA256: sum([]byte("abc"))}); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(f.svc.path(c.ID)); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Open(f.ctx, admin, c.ID, "view"); !errors.Is(err, apperr.Conflict("capture_gone", "")) {
		t.Fatalf("%v", err)
	}
}
