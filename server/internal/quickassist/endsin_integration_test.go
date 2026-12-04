//go:build integration

package quickassist_test

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A runner is told how long its session has left and why it will end, so it can
// warn its user (ADR-0080): the nearer of the length limit and the idle limit.
func TestStatusTellsTheRunnerWhenAndWhyTheSessionWillEnd(t *testing.T) {
	f := newFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	_, dev := f.active(tech)

	st, err := f.svc.Status(f.ctx, dev)
	if err != nil || st.State != quickassist.SessionActive {
		t.Fatalf("status: %+v %v", st, err)
	}
	// A fresh session: the idle limit (30 minutes) is nearer than 8 hours.
	if st.EndsFor != quickassist.EndIdle || st.EndsInSeconds < 29*60 || st.EndsInSeconds > 30*60 {
		t.Fatalf("fresh: %+v", st)
	}
	// Four minutes of length left: the length limit is nearer, and the warning window has begun.
	f.exec(`UPDATE quick_assist_sessions SET expires_at = now() + interval '4 minutes' WHERE device_id = $1`, dev)
	if st, _ = f.svc.Status(f.ctx, dev); st.EndsFor != quickassist.EndMaxLength || st.EndsInSeconds < 235 || st.EndsInSeconds > 240 {
		t.Fatalf("near the length limit: %+v", st)
	}
	// An ended session has no countdown.
	f.exec(`UPDATE quick_assist_sessions SET expires_at = now() - interval '1 second' WHERE device_id = $1`, dev)
	if st, _ = f.svc.Status(f.ctx, dev); st.State != quickassist.SessionEnded || st.EndsInSeconds != 0 || st.EndsFor != "" {
		t.Fatalf("ended: %+v", st)
	}
}
