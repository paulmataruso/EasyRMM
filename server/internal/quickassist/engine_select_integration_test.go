//go:build integration

package quickassist_test

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// session starts a session of a computer of the given system from a new link
// and returns the engine it was given and the note the session row shows.
func (f *fx) sessionOn(tech access.Caller, platform, linkEngine string) (engine, note string) {
	f.t.Helper()
	l, err := f.svc.CreateLink(f.ctx, tech, quickassist.CreateInput{OrganizationID: f.acme, Kind: quickassist.KindOneTime, Name: "Support", Engine: linkEngine})
	if err != nil {
		f.t.Fatal(err)
	}
	tr, _, err := f.svc.Download(f.ctx, f.ip(), l.Token)
	if err != nil {
		f.t.Fatal(err)
	}
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	res, err := f.svc.Enroll(f.ctx, f.ip(), quickassist.EnrollRequest{
		Ticket: base64.StdEncoding.EncodeToString(tr), PublicKey: base64.StdEncoding.EncodeToString(pub), Code: "123456", Consent: true,
		Facts: quickassist.Facts{Hostname: "pc-1", Platform: platform, OS: "Test OS", Version: "1.0", Arch: "amd64"},
	})
	if err != nil {
		f.t.Fatal(err)
	}
	st, err := f.svc.Status(f.ctx, uuid.MustParse(res.DeviceID))
	if err != nil {
		f.t.Fatal(err)
	}
	list, err := f.svc.ListSessions(f.ctx, tech, f.acme, []string{quickassist.SessionRequested})
	if err != nil {
		f.t.Fatal(err)
	}
	for _, s := range list {
		if s.ID.String() == res.SessionID {
			if s.Engine != st.Engine {
				f.t.Fatalf("the runner is told %q, the row says %q", st.Engine, s.Engine)
			}
			f.exec(`UPDATE quick_assist_sessions SET state = 'ended' WHERE id = $1`, res.SessionID)
			return s.Engine, s.EngineNote
		}
	}
	f.t.Fatal("session not listed")
	return "", ""
}

// The narrowest choice wins: the link, then the organization, then the
// platform's default for the system. Everything ships as MeshAgent, and an
// engine that cannot serve the computer falls back to it with the reason on
// the session row.
func TestEngineSelection(t *testing.T) {
	f := newFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	admin := f.user(rbac.RoleOrgAdmin, f.acme)
	other := f.user(rbac.RoleOrgAdmin, f.globe)
	platform := access.System("test")

	if e, n := f.sessionOn(tech, "windows", ""); e != quickassist.EngineMesh || n != "" {
		t.Fatalf("shipped default: %s %q", e, n)
	}
	d, err := f.svc.EngineDefaults(f.ctx)
	if err != nil || d.Windows != quickassist.EngineMesh || d.Linux != quickassist.EngineMesh {
		t.Fatalf("defaults %+v %v", d, err)
	}

	// The platform default needs the platform-wide settings permission, and
	// names only an engine that can serve that system.
	direct := quickassist.EngineDirect
	if _, err := f.svc.SetEngineDefaults(f.ctx, admin, quickassist.EngineDefaultsPatch{Windows: &direct}); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("an organization administrator changed the platform default: %v", err)
	}
	if _, err := f.svc.SetEngineDefaults(f.ctx, platform, quickassist.EngineDefaultsPatch{Linux: &direct}); err == nil {
		t.Fatal("Direct was made the default for a system it is not built for")
	}
	bad := "teamviewer"
	if _, err := f.svc.SetEngineDefaults(f.ctx, platform, quickassist.EngineDefaultsPatch{Windows: &bad}); err == nil {
		t.Fatal("an unknown engine was accepted")
	}
	if _, err := f.svc.SetEngineDefaults(f.ctx, platform, quickassist.EngineDefaultsPatch{Windows: &direct}); err != nil {
		t.Fatal(err)
	}
	if e, _ := f.sessionOn(tech, "windows", ""); e != quickassist.EngineDirect {
		t.Fatalf("platform default: %s", e)
	}
	if e, n := f.sessionOn(tech, "linux", ""); e != quickassist.EngineMesh || n != "" {
		t.Fatalf("the other system kept its default: %s %q", e, n)
	}

	// The organization overrides the platform; only who owns its settings may.
	if err := f.svc.SetOrgEngine(f.ctx, tech, f.acme, quickassist.EngineMesh); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a technician set the organization's engine: %v", err)
	}
	if err := f.svc.SetOrgEngine(f.ctx, other, f.acme, quickassist.EngineMesh); err == nil {
		t.Fatal("an administrator of another organization set this one's engine")
	}
	if err := f.svc.SetOrgEngine(f.ctx, admin, f.acme, "bogus"); err == nil {
		t.Fatal("an unknown engine was accepted")
	}
	if err := f.svc.SetOrgEngine(f.ctx, admin, f.acme, quickassist.EngineMesh); err != nil {
		t.Fatal(err)
	}
	if e, err := f.svc.OrgEngine(f.ctx, tech, f.acme); err != nil || e != quickassist.EngineMesh {
		t.Fatalf("org engine %q %v", e, err)
	}
	if e, _ := f.sessionOn(tech, "windows", ""); e != quickassist.EngineMesh {
		t.Fatalf("organization choice: %s", e)
	}

	// The link overrides both, and a link may ask for what the system cannot
	// give: the session falls back, visibly.
	if e, _ := f.sessionOn(tech, "windows", quickassist.EngineDirect); e != quickassist.EngineDirect {
		t.Fatalf("link choice: %s", e)
	}
	e, n := f.sessionOn(tech, "linux", quickassist.EngineDirect)
	if e != quickassist.EngineMesh || n == "" {
		t.Fatalf("fallback: %s %q", e, n)
	}
	if _, err := f.svc.CreateLink(f.ctx, tech, quickassist.CreateInput{OrganizationID: f.acme, Kind: quickassist.KindOneTime, Engine: "bogus"}); err == nil {
		t.Fatal("a link with an unknown engine was made")
	}

	// Back to inheriting; every change is audited.
	if err := f.svc.SetOrgEngine(f.ctx, admin, f.acme, ""); err != nil {
		t.Fatal(err)
	}
	if e, _ := f.sessionOn(tech, "windows", ""); e != quickassist.EngineDirect {
		t.Fatalf("inheriting again: %s", e)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, quickassist.ActionEngineSelect); n != 3 {
		t.Fatalf("%d selection audit rows, want 3", n)
	}
}
