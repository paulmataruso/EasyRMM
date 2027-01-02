//go:build integration

package app_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/qaticket"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// putRaw sends a file as the request's body, as the console's logo upload does.
func (c *client) putRaw(method, path string, body []byte) response {
	c.h.t.Helper()
	req, err := http.NewRequest(method, c.h.srv.URL+path, bytes.NewReader(body))
	if err != nil {
		c.h.t.Fatal(err)
	}
	req.Host = "rmm.test"
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("Origin", c.origin)
	req.Header.Set("X-CSRF-Token", c.csrf)
	resp, err := c.http.Do(req)
	if err != nil {
		c.h.t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	b, _ := io.ReadAll(resp.Body)
	return response{status: resp.StatusCode, body: b, header: resp.Header}
}

func testPNG(t *testing.T, w, h int) []byte {
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for i := 0; i < len(img.Pix); i += 4 {
		img.Pix[i], img.Pix[i+1], img.Pix[i+2], img.Pix[i+3] = 10, 120, 200, 255
	}
	img.SetNRGBA(0, 0, color.NRGBA{R: 255, A: 255})
	var b bytes.Buffer
	if err := png.Encode(&b, img); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

// The splash branding (ADR-0080): the settings page's API needs the
// platform-wide settings permission, keeps only pixels, audits every change
// with the old and new text and the logo's hash, and the runner reads it.
func TestHTTPQuickAssistBranding(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	const base = "/api/v1/quickassist/branding"

	type branding struct {
		Title      string `json:"title"`
		Message    string `json:"message"`
		HasLogo    bool   `json:"hasLogo"`
		LogoSHA256 string `json:"logoSha256"`
		Theme      string `json:"theme"`
		Accent     string `json:"accent"`
		Banner     string `json:"banner"`
	}
	var b branding
	admin.expect(http.StatusOK, "GET", base, nil, &b)
	if b.Title != "" || b.Message != "" || b.HasLogo {
		t.Fatalf("default: %+v", b)
	}
	wantStatus(t, admin.do("GET", base+"/logo", nil), http.StatusNotFound, "not_found")

	// Not for a technician, and not signed out.
	invite(t, h, admin, "tess@acme.example", []map[string]any{{"role": "technician", "organizationId": acme}})
	tech := h.client()
	tech.signIn("tess@acme.example", "a long and unusual passphrase", "")
	wantStatus(t, tech.do("GET", base, nil), http.StatusForbidden, "forbidden")
	wantStatus(t, tech.do("PUT", base, map[string]string{"title": "x"}), http.StatusForbidden, "forbidden")
	if r := tech.putRaw("POST", base+"/logo", testPNG(t, 64, 64)); r.status != http.StatusForbidden {
		t.Fatalf("a technician set the logo: %d", r.status)
	}
	wantStatus(t, tech.do("DELETE", base, nil), http.StatusForbidden, "forbidden")
	wantStatus(t, h.client().do("GET", base, nil), http.StatusUnauthorized, "")

	// The text.
	admin.expect(http.StatusOK, "PUT", base, map[string]string{"title": "  Acme IT  ", "message": "We are here to help.\nCall us."}, &b)
	if b.Title != "Acme IT" || b.Message != "We are here to help.\nCall us." {
		t.Fatalf("text: %+v", b)
	}
	for name, body := range map[string]map[string]string{
		"long title":     {"title": strings.Repeat("a", 61)},
		"long message":   {"message": strings.Repeat("a", 301)},
		"control in it":  {"title": "a\x07b"},
		"zero width":     {"title": "a\u200bb"},
		"newline in it":  {"title": "a\nb"},
		"direction mark": {"message": "a\u202eb"},
	} {
		if r := admin.do("PUT", base, body); r.status != http.StatusUnprocessableEntity {
			t.Errorf("%s: status %d", name, r.status)
		}
	}
	wantStatus(t, admin.do("PUT", base, "nope"), http.StatusBadRequest, "")
	admin.expect(http.StatusOK, "GET", base, nil, &b)
	if b.Title != "Acme IT" {
		t.Fatalf("a refused change was kept: %+v", b)
	}

	// The logo: a JPEG with trailing junk comes back as a PNG that holds
	// nothing but pixels; hostile files are refused and change nothing.
	var jb bytes.Buffer
	if err := jpeg.Encode(&jb, image.NewRGBA(image.Rect(0, 0, 600, 300)), nil); err != nil {
		t.Fatal(err)
	}
	r := admin.putRaw("POST", base+"/logo", append(jb.Bytes(), []byte("<script>alert(1)</script>")...))
	if r.status != http.StatusOK {
		t.Fatalf("logo: %d %s", r.status, r.body)
	}
	if err := json.Unmarshal(r.body, &b); err != nil || !b.HasLogo || len(b.LogoSHA256) != 64 {
		t.Fatalf("logo reply: %s", r.body)
	}
	lr := admin.do("GET", base+"/logo", nil)
	cfg, err := png.DecodeConfig(bytes.NewReader(lr.body))
	if err != nil || lr.header.Get("Content-Type") != "image/png" || lr.header.Get("X-Content-Type-Options") != "nosniff" || cfg.Width != 256 || cfg.Height != 128 {
		t.Fatalf("the logo served: %v %v %+v", err, lr.header, cfg)
	}
	if bytes.Contains(lr.body, []byte("script")) {
		t.Fatal("trailing data survived")
	}
	if sum := sha256.Sum256(lr.body); hex.EncodeToString(sum[:]) != b.LogoSHA256 {
		t.Error("the hash is not the stored picture's")
	}
	hash := b.LogoSHA256
	huge := testPNG(t, 4100, 2)
	for name, file := range map[string][]byte{
		"empty":     {},
		"not image": []byte("MZ this is a program"),
		"gif":       []byte("GIF89a\x01\x00\x01\x00\x00\x00\x00;"),
		"truncated": testPNG(t, 64, 64)[:100],
		"huge side": huge,
		"too small": testPNG(t, 4, 4),
		"svg":       []byte(`<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><script>1</script></svg>`),
	} {
		if r := admin.putRaw("POST", base+"/logo", file); r.status != http.StatusUnprocessableEntity {
			t.Errorf("%s: status %d %s", name, r.status, r.body)
		}
	}
	if r := admin.putRaw("POST", base+"/logo", make([]byte, 2<<20+10)); r.status != http.StatusRequestEntityTooLarge {
		t.Errorf("2 MB+: status %d", r.status)
	}
	admin.expect(http.StatusOK, "GET", base, nil, &b)
	if b.LogoSHA256 != hash {
		t.Fatal("a refused logo replaced the stored one")
	}

	// The runner reads it (the route is signed: unsigned is refused).
	wantStatus(t, h.client().do("POST", qaticket.PathBranding, map[string]string{}), http.StatusUnauthorized, "")
	rb, err := h.deps.QuickAssist.RunnerBranding(context.Background())
	if err != nil || rb.Title != "Acme IT" || rb.LogoSHA256 != hash {
		t.Fatalf("runner branding: %+v %v", rb, err)
	}
	if raw, err := base64.StdEncoding.DecodeString(rb.Logo); err != nil || !bytes.Equal(raw, lr.body) {
		t.Fatalf("the runner's logo is not the stored PNG: %v", err)
	}

	// Every change is audited with the old and new text and the hash.
	var details []byte
	if err := h.db.DB.ReadTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), `SELECT details FROM audit_log WHERE action = 'quickassist.branding.update'
			AND details->'title'->>'old' = 'Acme IT' ORDER BY id DESC LIMIT 1`).Scan(&details)
	}); err != nil {
		t.Fatalf("no audit row for the logo change: %v", err)
	}
	var d struct {
		LogoHash map[string]string `json:"logoHash"`
	}
	if err := json.Unmarshal(details, &d); err != nil || d.LogoHash["old"] != "" || d.LogoHash["new"] != hash {
		t.Errorf("audit details: %s", details)
	}
	var n int
	if err := h.db.DB.ReadTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), `SELECT count(*) FROM audit_log WHERE action = 'quickassist.branding.update'`).Scan(&n)
	}); err != nil || n != 2 {
		t.Fatalf("audited %d changes, want 2 (the text and the logo): %v", n, err)
	}

	// The v2 appearance (ADR-0145): the app theme, accent color and overlay-bar
	// template, which the runner configuration carries; bad values are refused.
	admin.expect(http.StatusOK, "PUT", base, map[string]string{"theme": "light", "accent": "#12ab34", "banner": "%technician% on %computer%"}, &b)
	if b.Theme != "light" || b.Accent != "#12ab34" || b.Banner != "%technician% on %computer%" {
		t.Fatalf("appearance: %+v", b)
	}
	for name, body := range map[string]map[string]string{
		"bad theme":   {"theme": "purple"},
		"bad accent":  {"accent": "red"},
		"long banner": {"banner": strings.Repeat("x", 121)},
	} {
		if r := admin.do("PUT", base, body); r.status != http.StatusUnprocessableEntity {
			t.Errorf("%s: status %d", name, r.status)
		}
	}
	if rc, err := h.deps.QuickAssist.RunnerConfig(context.Background()); err != nil || rc.Theme != "light" || rc.Accent != "#12ab34" || rc.Banner != "%technician% on %computer%" {
		t.Fatalf("runner config: %+v %v", rc, err)
	}

	// Remove the logo, then reset everything.
	admin.expect(http.StatusOK, "DELETE", base+"/logo", nil, &b)
	if b.HasLogo || b.Title != "Acme IT" {
		t.Fatalf("after removing the logo: %+v", b)
	}
	admin.expect(http.StatusOK, "DELETE", base, nil, &b)
	if b.Title != "" || b.Message != "" || b.HasLogo {
		t.Fatalf("after reset: %+v", b)
	}
	wantStatus(t, admin.do("GET", base+"/logo", nil), http.StatusNotFound, "not_found")
}
