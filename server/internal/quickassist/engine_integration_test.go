//go:build integration

package quickassist_test

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A session starts on MeshAgent; the runner is told so. When the chosen engine
// cannot start, the runner's fallback sets MeshAgent and the reason, which the
// console reads on the session row, and the change is audited.
func TestEngineDefaultAndFallback(t *testing.T) {
	f := newFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	res, err := f.runner(f.oneTime(tech, f.acme).Token, "123456")
	if err != nil {
		t.Fatal(err)
	}
	sid, dev := uuid.MustParse(res.SessionID), uuid.MustParse(res.DeviceID)
	st, err := f.svc.Status(f.ctx, dev)
	if err != nil || st.Engine != quickassist.EngineMesh {
		t.Fatalf("engine %q %v", st.Engine, err)
	}
	// Nothing to fall back from while the session already uses MeshAgent.
	if err := f.svc.FallbackToMesh(f.ctx, dev, "x"); err == nil {
		t.Fatal("fallback accepted for a MeshAgent session")
	}
	f.exec(`UPDATE quick_assist_sessions SET engine = 'direct' WHERE id = $1`, sid)
	if st, _ := f.svc.Status(f.ctx, dev); st.Engine != quickassist.EngineDirect {
		t.Fatalf("engine %q", st.Engine)
	}
	if err := f.svc.FallbackToMesh(f.ctx, dev, "direct could not start (not available on this computer)"); err != nil {
		t.Fatal(err)
	}
	list, err := f.svc.ListSessions(f.ctx, tech, f.acme, []string{quickassist.SessionRequested})
	if err != nil || len(list) != 1 {
		t.Fatalf("list %v %v", list, err)
	}
	if list[0].Engine != quickassist.EngineMesh || list[0].EngineNote == "" {
		t.Fatalf("row %+v", list[0])
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, quickassist.ActionEngineFallback); n != 1 {
		t.Fatalf("%d fallback audit rows", n)
	}
}
