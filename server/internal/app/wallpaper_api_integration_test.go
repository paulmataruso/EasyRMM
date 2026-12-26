//go:build integration

package app_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/binary"
	"encoding/json"
	"hash/crc32"
	"image"
	"image/jpeg"
	"image/png"
	"io"
	"net/http"
	"testing"

	agentclient "github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/wallpaperdesign"
)

// raws sends bytes as the request body.
func raws(b []byte) func(*http.Request) {
	return func(r *http.Request) {
		r.Header.Set("Content-Type", "application/octet-stream")
		r.Body, r.ContentLength = io.NopCloser(bytes.NewReader(b)), int64(len(b))
	}
}

func pngOf(t *testing.T, w, h int) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := png.Encode(&b, image.NewRGBA(image.Rect(0, 0, w, h))); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

// bomb is a few bytes whose header claims a picture of 60000 by 60000.
func bomb(t *testing.T) []byte {
	b := pngOf(t, 1, 1)
	binary.BigEndian.PutUint32(b[16:], 60000)
	binary.BigEndian.PutUint32(b[20:], 60000)
	binary.BigEndian.PutUint32(b[29:], crc32.ChecksumIEEE(b[12:29]))
	return b
}

type wallpaperOverview struct {
	Default string
	Designs []struct{ ID, Name string }

	Organizations []struct {
		ID, Name, Design string
		Show             bool
	}
}

type wallpaperDesignView struct {
	ID, Name string
	Document *wallpaperdesign.Design
}

func TestWallpaperAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var globex, acmeSite, globexSite idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations", map[string]string{"name": "Globex", "timezone": "UTC"}, &globex)
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &acmeSite)
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+globex.ID+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &globexSite)

	var over wallpaperOverview
	admin.expect(http.StatusOK, "GET", "/api/v1/wallpaper", nil, &over)
	if over.Default != "builtin" || len(over.Designs) != 1 || len(over.Organizations) != 2 || over.Organizations[0].Design != "default" || !over.Organizations[0].Show {
		t.Fatalf("overview %+v", over)
	}
	var builtin wallpaperDesignView
	admin.expect(http.StatusOK, "GET", "/api/v1/wallpaper/designs/builtin", nil, &builtin)
	wantStatus(t, admin.do("PUT", "/api/v1/wallpaper/designs/builtin", builtin), http.StatusNotFound, "not_found")

	// --- Designs ----------------------------------------------------------
	var d wallpaperDesignView
	admin.expect(http.StatusCreated, "POST", "/api/v1/wallpaper/designs", map[string]string{"name": "Acme brand"}, &d)
	wantStatus(t, admin.do("POST", "/api/v1/wallpaper/designs", map[string]string{"name": "acme BRAND"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/wallpaper/designs", map[string]string{"name": "EasyRMM default"}), http.StatusUnprocessableEntity, "validation_failed")
	path := "/api/v1/wallpaper/designs/" + d.ID

	// --- Uploads ----------------------------------------------------------
	assets := path + "/assets"
	for name, body := range map[string][]byte{
		"not a picture": []byte("<svg/>"), "gif": []byte("GIF89a\x01\x00\x01\x00\x00\x00\x00;"), "too big": make([]byte, 8<<20+10),
		"bomb": bomb(t), "too wide": pngOf(t, 8001, 2), "damaged": pngOf(t, 200, 200)[:60],
	} {
		r := admin.do("POST", assets, nil, raws(body))
		if r.status != http.StatusUnprocessableEntity {
			t.Errorf("%s: %d %s", name, r.status, r.body)
		}
	}
	var asset struct {
		SHA256, ContentType string
		Width, Height       int
	}
	upload := func(b []byte) {
		t.Helper()
		r := admin.do("POST", assets, nil, raws(b))
		wantStatus(t, r, http.StatusCreated, "")
		r.decode(t, &asset)
	}
	var jpg bytes.Buffer
	if err := jpeg.Encode(&jpg, image.NewRGBA(image.Rect(0, 0, 8000, 100)), nil); err != nil {
		t.Fatal(err)
	}
	upload(jpg.Bytes())
	if asset.ContentType != "image/jpeg" || asset.Width != 3840 || asset.Height != 48 {
		t.Fatalf("not scaled down: %+v", asset)
	}
	upload(pngOf(t, 40, 20))
	logo := asset.SHA256
	got := admin.do("GET", assets+"/"+logo, nil)
	if got.status != http.StatusOK || got.header.Get("Content-Type") != "image/png" || wallpaperdesign.Hash(got.body) != logo {
		t.Fatalf("asset: %d %v", got.status, got.header)
	}
	wantStatus(t, admin.do("GET", assets+"/"+wallpaperdesign.Hash(nil), nil), http.StatusNotFound, "not_found")

	// --- Saving -----------------------------------------------------------
	d.Document.Layers = append(d.Document.Layers, wallpaperdesign.Layer{ID: "logo", Type: "image", Anchor: "top-left", X: 2, Y: 2, Width: 10, Opacity: 1, Image: logo})
	admin.expect(http.StatusOK, "PUT", path, map[string]any{"name": "Acme brand", "document": d.Document}, nil)
	bad := *d.Document
	bad.Background.Color = "red"
	wantStatus(t, admin.do("PUT", path, map[string]any{"name": "x", "document": bad}), http.StatusUnprocessableEntity, "validation_failed")
	bad = *d.Document
	bad.Background.Image, bad.Background.Fit = wallpaperdesign.Hash(nil), "fill"
	wantStatus(t, admin.do("PUT", path, map[string]any{"name": "x", "document": bad}), http.StatusUnprocessableEntity, "validation_failed")
	var copied wallpaperDesignView
	admin.expect(http.StatusCreated, "POST", "/api/v1/wallpaper/designs", map[string]string{"name": "Copy", "copyOf": d.ID}, &copied)
	admin.expect(http.StatusOK, "GET", "/api/v1/wallpaper/designs/"+copied.ID+"/assets/"+logo, nil, nil)

	// --- Assignment and permissions ---------------------------------------
	org := "/api/v1/wallpaper/organizations/"
	admin.expect(http.StatusNoContent, "PUT", org+acme, map[string]any{"design": d.ID}, nil)
	wantStatus(t, admin.do("PUT", org+acme, map[string]any{"design": "nope"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("PUT", org+acme, map[string]any{}), http.StatusUnprocessableEntity, "validation_failed")

	invite(t, h, admin, "olga@globex.example", []map[string]any{{"role": "org_admin", "organizationId": globex.ID}})
	olga := h.client()
	olga.enroll("olga@globex.example", "a long and unusual passphrase")
	// An organization's administrator may be the client's own person: no list of
	// designs, no choosing, no switch; only the name of their own design.
	var shown struct {
		Design string
		Show   bool
	}
	olga.expect(http.StatusOK, "GET", org+globex.ID, nil, &shown)
	if shown.Design != "EasyRMM default" || !shown.Show {
		t.Fatalf("own organization: %+v", shown)
	}
	wantStatus(t, olga.do("GET", org+acme, nil), http.StatusNotFound, "not_found")
	wantStatus(t, olga.do("PUT", org+acme, map[string]any{"show": false}), http.StatusForbidden, "forbidden")
	wantStatus(t, olga.do("GET", "/api/v1/wallpaper", nil), http.StatusForbidden, "forbidden")
	wantStatus(t, olga.do("PUT", org+globex.ID, map[string]any{"design": d.ID}), http.StatusForbidden, "forbidden")
	wantStatus(t, olga.do("PUT", org+globex.ID, map[string]any{"show": false}), http.StatusForbidden, "forbidden")
	wantStatus(t, olga.do("PUT", "/api/v1/organizations/"+globex.ID, map[string]any{"name": "Globex", "sessionWallpaper": false}), http.StatusForbidden, "forbidden")
	olga.expect(http.StatusOK, "PUT", "/api/v1/organizations/"+globex.ID, map[string]any{"name": "Globex", "sessionWallpaper": true}, nil)
	admin.expect(http.StatusOK, "GET", org+acme, nil, &shown)
	if shown.Design != "Acme brand" || !shown.Show {
		t.Fatalf("acme: %+v", shown)
	}
	// A super administrator sets Globex's, and its administrator reads the name.
	admin.expect(http.StatusNoContent, "PUT", org+globex.ID, map[string]any{"design": copied.ID, "show": false}, nil)
	olga.expect(http.StatusOK, "GET", org+globex.ID, nil, &shown)
	if shown.Design != "Copy" || shown.Show {
		t.Fatalf("own organization: %+v", shown)
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/organizations/"+globex.ID, map[string]any{"name": "Globex", "sessionWallpaper": true}, nil)
	admin.expect(http.StatusNoContent, "PUT", org+globex.ID, map[string]any{"design": "builtin"}, nil)
	for _, r := range []response{
		olga.do("GET", path, nil), olga.do("GET", assets+"/"+logo, nil), olga.do("POST", assets, nil, raws(pngOf(t, 2, 2))),
		olga.do("POST", "/api/v1/wallpaper/designs", map[string]string{"name": "Mine"}), olga.do("DELETE", path, nil),
		olga.do("PUT", path, map[string]any{"name": "x", "document": d.Document}), olga.do("PUT", "/api/v1/wallpaper/default", map[string]string{"design": d.ID}),
		olga.do("POST", path+"/preview", map[string]any{}),
	} {
		wantStatus(t, r, http.StatusForbidden, "forbidden")
	}
	invite(t, h, admin, "tess@acme.example", []map[string]any{{"role": "technician", "organizationId": acme}})
	tess := h.client()
	tess.enroll("tess@acme.example", "a long and unusual passphrase")
	wantStatus(t, tess.do("GET", "/api/v1/wallpaper", nil), http.StatusForbidden, "forbidden")
	wantStatus(t, tess.do("GET", org+acme, nil), http.StatusForbidden, "forbidden")
	wantStatus(t, h.client().do("GET", "/api/v1/wallpaper", nil), http.StatusUnauthorized, "unauthenticated")
	if r := admin.do("GET", "/api/v1/wallpaper/fonts/mono", nil); r.status != http.StatusOK || r.header.Get("Content-Type") != "font/ttf" {
		t.Fatal("font", r.status)
	}
	wantStatus(t, admin.do("GET", "/api/v1/wallpaper/fonts/comic", nil), http.StatusNotFound, "not_found")

	// --- What an agent reads ----------------------------------------------
	ctx := context.Background()
	enrollAt := func(site, host string) (*agentclient.Client, string) {
		t.Helper()
		var tok struct{ Secret string }
		admin.expect(http.StatusCreated, "POST", "/api/v1/sites/"+site+"/enrollment-tokens", map[string]any{"name": host, "expiresInDays": 1}, &tok)
		c, key := h.agentClient(), newKey(t)
		resp, err := c.Enroll(ctx, tok.Secret, key.Public().(ed25519.PublicKey), facts(host))
		if err != nil {
			t.Fatal(err)
		}
		c.SetIdentity(resp.DeviceID, key)
		return c, resp.DeviceID
	}
	mine, device := enrollAt(acmeSite.ID, "acme-pc")
	other, _ := enrollAt(globexSite.ID, "globex-pc")

	doc, err := mine.WallpaperDesign(ctx, d.ID)
	if err != nil {
		t.Fatal(err)
	}
	if parsed, err := wallpaperdesign.Parse(doc); err != nil || len(parsed.Layers) != 2 {
		t.Fatalf("document %s: %v", doc, err)
	}
	if b, err := mine.WallpaperAsset(ctx, logo); err != nil || wallpaperdesign.Hash(b) != logo {
		t.Fatal("asset", err)
	}
	if _, err := mine.WallpaperDesign(ctx, copied.ID); agentclient.Code(err) != "not_found" {
		t.Fatal("a design that is not the organization's", err)
	}
	// Another organization's device gets neither, whatever it asks for.
	for _, show := range []bool{false, true} {
		admin.expect(http.StatusNoContent, "PUT", org+globex.ID, map[string]any{"show": show}, nil)
		if _, err := other.WallpaperDesign(ctx, d.ID); agentclient.Code(err) != "not_found" {
			t.Fatal("other organization's design", err)
		}
		if _, err := other.WallpaperAsset(ctx, logo); agentclient.Code(err) != "not_found" {
			t.Fatal("other organization's asset", err)
		}
	}

	// --- Preview ----------------------------------------------------------
	var preview struct {
		PNG     []byte
		Missing []string
	}
	admin.expect(http.StatusOK, "POST", path+"/preview", map[string]any{"document": d.Document, "width": 640, "height": 360, "deviceId": device}, &preview)
	img, err := png.Decode(bytes.NewReader(preview.PNG))
	if err != nil || img.Bounds().Dx() != 640 || len(preview.Missing) == 0 {
		t.Fatal("preview", err, preview.Missing)
	}
	wantStatus(t, admin.do("POST", path+"/preview", map[string]any{"document": d.Document, "width": 9000, "height": 360, "deviceId": device}), http.StatusUnprocessableEntity, "validation_failed")

	// --- Default, delete and audit ----------------------------------------
	admin.expect(http.StatusNoContent, "PUT", "/api/v1/wallpaper/default", map[string]string{"design": copied.ID}, nil)
	admin.expect(http.StatusNoContent, "PUT", org+acme, map[string]any{"design": "default"}, nil)
	if _, err := mine.WallpaperDesign(ctx, copied.ID); err != nil {
		t.Fatal("the default design", err)
	}
	admin.expect(http.StatusNoContent, "PUT", org+acme, map[string]any{"design": d.ID}, nil)
	admin.expect(http.StatusNoContent, "DELETE", path, nil, nil)
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/wallpaper/designs/"+copied.ID, nil, nil)
	wantStatus(t, admin.do("DELETE", path, nil), http.StatusNotFound, "not_found")
	admin.expect(http.StatusOK, "GET", "/api/v1/wallpaper", nil, &over)
	if over.Default != "builtin" || len(over.Designs) != 1 {
		t.Fatalf("after deleting: %+v", over)
	}
	for _, o := range over.Organizations {
		if o.ID == acme && o.Design != "default" {
			t.Fatalf("acme follows the default again: %+v", o)
		}
	}
	var audit struct{ Items []json.RawMessage }
	for _, action := range []string{"design_create", "design_update", "design_delete", "asset_upload", "default_set", "assign"} {
		admin.expect(http.StatusOK, "GET", "/api/v1/audit?action=wallpaper."+action, nil, &audit)
		if len(audit.Items) == 0 {
			t.Error("not audited:", action)
		}
	}
	// Nor does the audit log tell an organization's administrator of other
	// clients' designs.
	r := olga.do("GET", "/api/v1/audit?limit=200", nil)
	if r.status == http.StatusOK && bytes.Contains(r.body, []byte("Acme brand")) {
		t.Errorf("the audit log names another client's design: %s", r.body)
	}
}
