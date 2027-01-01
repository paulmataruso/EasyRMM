//go:build integration

package quickassist_test

import (
	"bytes"
	"image"
	"image/png"
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// superAdmin is a caller with the platform-wide settings permission, which the
// portal's settings need (a global, nil-organization super-admin assignment).
func (f *fx) superAdmin() access.Caller {
	f.t.Helper()
	f.n++
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, "super@example.test")
	p, err := rbac.NewPrincipal(id, []rbac.Assignment{{Role: rbac.RoleSuperAdmin}})
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: "super"})
}

func invalid(err error) bool {
	e, ok := apperr.As(err)
	return ok && e.Kind == apperr.KindInvalid
}

func forbidden(err error) bool {
	e, ok := apperr.As(err)
	return ok && e.Kind == apperr.KindForbidden
}

func TestPortalSettings(t *testing.T) {
	f := newFx(t)
	admin := f.superAdmin()

	// Off by default, and the public address is the console's /support page.
	p, err := f.svc.GetPortal(f.ctx, admin)
	if err != nil {
		t.Fatal(err)
	}
	if p.Enabled || p.OrganizationID != nil {
		t.Fatalf("portal is on before it is set: %+v", p)
	}
	if p.URL != server+"/support" {
		t.Fatalf("url %q", p.URL)
	}

	// Turning it on needs an organization for its sessions.
	if _, err := f.svc.SetPortal(f.ctx, admin, quickassist.PortalPatch{Enabled: true}); !invalid(err) {
		t.Fatalf("enabled with no organization: %v", err)
	}

	out, err := f.svc.SetPortal(f.ctx, admin, quickassist.PortalPatch{
		Enabled: true, OrganizationID: &f.acme, Headline: "Get help now", Message: "We are here for you.",
	})
	if err != nil {
		t.Fatal(err)
	}
	if !out.Enabled || out.OrganizationID == nil || *out.OrganizationID != f.acme || out.OrganizationName != "Acme" {
		t.Fatalf("set result: %+v", out)
	}

	got, err := f.svc.GetPortal(f.ctx, admin)
	if err != nil {
		t.Fatal(err)
	}
	if !got.Enabled || got.Headline != "Get help now" || got.Message != "We are here for you." || got.OrganizationName != "Acme" {
		t.Fatalf("get after set: %+v", got)
	}

	// An ordinary organization caller may not read or write the portal.
	tech := f.user(rbac.RoleTechnician, f.acme)
	if _, err := f.svc.GetPortal(f.ctx, tech); !forbidden(err) {
		t.Fatalf("technician read: %v", err)
	}
	if _, err := f.svc.SetPortal(f.ctx, tech, quickassist.PortalPatch{Enabled: false}); !forbidden(err) {
		t.Fatalf("technician write: %v", err)
	}

	// A headline past its limit is refused.
	if _, err := f.svc.SetPortal(f.ctx, admin, quickassist.PortalPatch{
		Enabled: true, OrganizationID: &f.acme, Headline: strings.Repeat("x", quickassist.MaxPortalHeadline+1),
	}); !invalid(err) {
		t.Fatalf("over-long headline: %v", err)
	}
}

func TestPortalStartCreatesIdentifiedSession(t *testing.T) {
	f := newFx(t)
	admin := f.superAdmin()
	if _, err := f.svc.SetPortal(f.ctx, admin, quickassist.PortalPatch{Enabled: true, OrganizationID: &f.acme}); err != nil {
		t.Fatal(err)
	}

	in := quickassist.PortalIntake{Name: "Jane Doe", Company: "Acme Plumbing", Phone: "555-0100", Issue: "Printer will not print."}
	trailer, err := f.svc.StartPortalSession(f.ctx, f.ip(), in)
	if err != nil {
		t.Fatal(err)
	}
	if len(trailer) == 0 {
		t.Fatal("no ticket trailer")
	}

	// The mint is one non-test, portal link for the chosen organization, already
	// used, so only the one enrollment can follow it.
	if n := f.count(`SELECT count(*) FROM quick_assist_links WHERE portal AND NOT test AND state = 'used' AND organization_id = $1
		AND intake_name = 'Jane Doe' AND intake_company = 'Acme Plumbing'`, f.acme); n != 1 {
		t.Fatalf("minted links: %d", n)
	}

	res, err := f.enroll(trailer, "123456")
	if err != nil {
		t.Fatalf("enroll: %v", err)
	}
	if res == nil {
		t.Fatal("no enroll result")
	}

	ss, err := f.svc.ListSessions(f.ctx, admin, f.acme, []string{"requested"})
	if err != nil {
		t.Fatal(err)
	}
	if len(ss) != 1 {
		t.Fatalf("sessions: %d", len(ss))
	}
	r := ss[0].Requester
	if r == nil {
		t.Fatal("session has no requester")
	}
	if r.Name != "Jane Doe" || r.Company != "Acme Plumbing" || r.Phone != "555-0100" || r.Issue != "Printer will not print." {
		t.Fatalf("requester: %+v", *r)
	}

	// The break-fix request opened a notice for the technicians.
	if n := f.count(`SELECT count(*) FROM notices WHERE kind = 'quick_assist_request' AND organization_id = $1 AND resolved_at IS NULL`, f.acme); n != 1 {
		t.Fatalf("notices: %d", n)
	}
}

func TestPortalStartRefusedWhenOff(t *testing.T) {
	f := newFx(t)
	// Never enabled.
	if _, err := f.svc.StartPortalSession(f.ctx, f.ip(), quickassist.PortalIntake{Name: "Jane"}); err != quickassist.ErrLinkUnavailable {
		t.Fatalf("start with portal off: %v", err)
	}

	// Enabled, but the caller gives no name and no company.
	admin := f.superAdmin()
	if _, err := f.svc.SetPortal(f.ctx, admin, quickassist.PortalPatch{Enabled: true, OrganizationID: &f.acme}); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.StartPortalSession(f.ctx, f.ip(), quickassist.PortalIntake{Issue: "help"}); !invalid(err) {
		t.Fatalf("start with no identity: %v", err)
	}
}

// smallPNG is a valid PNG large enough for the branding to accept.
func smallPNG(t *testing.T) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := png.Encode(&b, image.NewNRGBA(image.Rect(0, 0, 32, 32))); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

// TestPortalServesRunnerEndToEnd drives the public page, the shared logo and the
// one-step start over real HTTP against the real runner build, so the whole
// front door is exercised as a caller meets it.
func TestPortalServesRunnerEndToEnd(t *testing.T) {
	e := newE2E(t)
	admin := e.superAdmin()

	// While the portal is off, the page is closed and a start is refused, even
	// though the runner build is there to hand out.
	if off, err := http.Get(e.url + "/support"); err != nil {
		t.Fatal(err)
	} else {
		_, _ = io.Copy(io.Discard, off.Body)
		_ = off.Body.Close()
		if off.StatusCode != http.StatusNotFound {
			t.Fatalf("page while off: %d", off.StatusCode)
		}
	}
	if refused, err := http.PostForm(e.url+"/support/start", url.Values{"name": {"Jane"}, "os": {"linux"}}); err != nil {
		t.Fatal(err)
	} else {
		_, _ = io.Copy(io.Discard, refused.Body)
		_ = refused.Body.Close()
		if refused.StatusCode != http.StatusNotFound {
			t.Fatalf("start while off: %d", refused.StatusCode)
		}
	}

	if _, err := e.svc.SetPortal(e.ctx, admin, quickassist.PortalPatch{
		Enabled: true, OrganizationID: &e.acme, Headline: "Get help now", Message: "We are here.",
	}); err != nil {
		t.Fatal(err)
	}
	logo := smallPNG(t)
	if _, err := e.svc.SetBranding(e.ctx, admin, quickassist.BrandingPatch{}, &logo, false); err != nil {
		t.Fatal(err)
	}

	// The landing page opens, branded for the organization.
	page, err := http.Get(e.url + "/support")
	if err != nil {
		t.Fatal(err)
	}
	pb, _ := io.ReadAll(page.Body)
	_ = page.Body.Close()
	if page.StatusCode != http.StatusOK || !strings.Contains(string(pb), "Acme") || !strings.Contains(string(pb), "Get help now") {
		t.Fatalf("page: %d %s", page.StatusCode, pb)
	}

	// The shared Quick Assist logo is served for the page's <img>.
	lg, err := http.Get(e.url + "/support/logo")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.Copy(io.Discard, lg.Body)
	_ = lg.Body.Close()
	if lg.StatusCode != http.StatusOK || lg.Header.Get("Content-Type") != "image/png" {
		t.Fatalf("logo: %d %q", lg.StatusCode, lg.Header.Get("Content-Type"))
	}

	// Start hands out the runner with its ticket, as the form's POST does.
	resp, err := http.PostForm(e.url+"/support/start", url.Values{
		"name": {"Jane Doe"}, "company": {"Acme Plumbing"}, "phone": {"555-0100"}, "issue": {"Printer is down."}, "os": {"linux"},
	})
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.Contains(resp.Header.Get("Content-Disposition"), "attachment") || len(body) == 0 {
		t.Fatalf("start: %d %q (%d bytes)", resp.StatusCode, resp.Header.Get("Content-Disposition"), len(body))
	}

	// It minted exactly one portal link for the organization, carrying the
	// caller's identity, ready for the runner to enroll against.
	if n := e.count(`SELECT count(*) FROM quick_assist_links WHERE portal AND organization_id = $1 AND intake_name = 'Jane Doe' AND intake_company = 'Acme Plumbing'`, e.acme); n != 1 {
		t.Fatalf("minted portal links: %d", n)
	}
}
