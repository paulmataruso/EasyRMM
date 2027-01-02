//go:build integration

package quickassist_test

import (
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestSessionOptionsRoundTrip(t *testing.T) {
	f := newFx(t)
	admin := f.superAdmin()

	if o, err := f.svc.GetSessionOptions(f.ctx, admin); err != nil || o.CodeFromTech {
		t.Fatalf("default session options: %+v %v", o, err)
	}
	if o, err := f.svc.SetSessionOptions(f.ctx, admin, quickassist.SessionOptionsPatch{CodeFromTech: true}); err != nil || !o.CodeFromTech {
		t.Fatalf("set: %+v %v", o, err)
	}
	if o, err := f.svc.GetSessionOptions(f.ctx, admin); err != nil || !o.CodeFromTech {
		t.Fatalf("get after set: %+v %v", o, err)
	}

	// An ordinary organization caller may neither read nor write the options.
	tech := f.user(rbac.RoleTechnician, f.acme)
	if _, err := f.svc.GetSessionOptions(f.ctx, tech); !forbidden(err) {
		t.Fatalf("technician read: %v", err)
	}
	if _, err := f.svc.SetSessionOptions(f.ctx, tech, quickassist.SessionOptionsPatch{CodeFromTech: false}); !forbidden(err) {
		t.Fatalf("technician write: %v", err)
	}
}

// TestTechIssuedCodeFlow drives the reverse-code mode (ADR-0145): no code is
// minted at enrolment, the ordinary accept is refused, the technician issues
// the code, and only the matching code the caller submits activates it.
func TestTechIssuedCodeFlow(t *testing.T) {
	f := newFx(t)
	admin := f.superAdmin()
	if _, err := f.svc.SetSessionOptions(f.ctx, admin, quickassist.SessionOptionsPatch{CodeFromTech: true}); err != nil {
		t.Fatal(err)
	}

	// The configuration the runner fetches reflects the mode and the defaults.
	if cfg, err := f.svc.RunnerConfig(f.ctx); err != nil || !cfg.CodeFromTech || cfg.Theme != quickassist.ThemeDark || cfg.Banner != quickassist.DefaultBanner {
		t.Fatalf("runner config: %+v %v", cfg, err)
	}

	tech := f.user(rbac.RoleTechnician, f.acme)
	res, err := f.runner(f.oneTime(tech, f.acme).Token, "123456")
	if err != nil {
		t.Fatal(err)
	}
	sid, dev := uuid.MustParse(res.SessionID), uuid.MustParse(res.DeviceID)

	// No code exists yet, so the caller is not awaiting one.
	if st, err := f.svc.Status(f.ctx, dev); err != nil || st.State != quickassist.SessionRequested || st.AwaitingCode {
		t.Fatalf("status before issue: %+v %v", st, err)
	}
	// The ordinary accept-by-code path is refused in this mode.
	if _, err := f.svc.Accept(f.ctx, tech, sid, "123456"); !conflict(err) {
		t.Fatalf("accept in tech-code mode: %v", err)
	}

	// The technician issues the code; the caller is now awaiting it.
	s, code, err := f.svc.IssueCode(f.ctx, tech, sid)
	if err != nil || s == nil || len(code) != 6 {
		t.Fatalf("issue code: %v %q", err, code)
	}
	if st, err := f.svc.Status(f.ctx, dev); err != nil || !st.AwaitingCode {
		t.Fatalf("status after issue: %+v %v", st, err)
	}

	// A wrong code is refused with the tries left; the right one activates.
	var wc *quickassist.ErrWrongCode
	if err := f.svc.SubmitCode(f.ctx, dev, "000000"); !errors.As(err, &wc) {
		t.Fatalf("wrong code: %v", err)
	}
	if err := f.svc.SubmitCode(f.ctx, dev, code); err != nil {
		t.Fatalf("right code: %v", err)
	}
	if st, err := f.svc.Status(f.ctx, dev); err != nil || st.State != quickassist.SessionActive {
		t.Fatalf("status after submit: %+v %v", st, err)
	}
}
