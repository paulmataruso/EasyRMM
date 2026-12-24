//go:build integration

package app_test

import (
	"bytes"
	"context"
	"encoding/json"
	"image"
	"image/png"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

func rawBody(name string, b []byte) func(*http.Request) {
	return func(r *http.Request) {
		r.Body = io.NopCloser(bytes.NewReader(b))
		r.ContentLength = int64(len(b))
		r.Header.Set("Content-Type", "application/octet-stream")
		r.Header.Set("X-File-Name", url.PathEscape(name))
	}
}

type attachmentView struct {
	ID           string `json:"id"`
	Subject      string `json:"subject"`
	Name         string `json:"name"`
	ContentType  string `json:"contentType"`
	Size         int64  `json:"size"`
	HasThumbnail bool   `json:"hasThumbnail"`
	Previewable  bool   `json:"previewable"`
	CanManage    bool   `json:"canManage"`
}

// TestAttachmentsAPI drives uploads, downloads and previews through the
// console API (ADR-0066, slice 3): the headers that keep a file from ever
// being served as a page, the limits, and the audit record of a download.
func TestAttachmentsAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ"}, &hq)
	subject := "/api/v1/attachments?subject=site:" + hq.ID

	img := image.NewNRGBA(image.Rect(0, 0, 600, 300))
	for i := range img.Pix {
		img.Pix[i] = uint8(i * 7)
	}
	var pb bytes.Buffer
	if err := png.Encode(&pb, img); err != nil {
		t.Fatal(err)
	}
	name := "Rack été \"1\".png"
	r := admin.do("POST", subject, nil, rawBody(name, pb.Bytes()))
	if r.status != http.StatusCreated {
		t.Fatalf("upload: %d %s", r.status, r.body)
	}
	var a attachmentView
	r.decode(t, &a)
	if a.Name != name || a.ContentType != "image/png" || !a.HasThumbnail || !a.Previewable || !a.CanManage || a.Subject != "site" {
		t.Fatalf("attachment %+v", a)
	}

	// A download is only ever a download.
	r = admin.do("GET", "/api/v1/attachments/"+a.ID+"/content", nil)
	if r.status != http.StatusOK || !bytes.Equal(r.body, pb.Bytes()) {
		t.Fatalf("download: %d, %d bytes", r.status, len(r.body))
	}
	for k, want := range map[string]string{
		"Content-Type":            "application/octet-stream",
		"X-Content-Type-Options":  "nosniff",
		"Content-Security-Policy": "default-src 'none'; sandbox",
		"Cache-Control":           "private, no-store",
		"Content-Length":          strconv.Itoa(pb.Len()),
	} {
		if got := r.header.Get(k); got != want {
			t.Errorf("%s = %q, want %q", k, got, want)
		}
	}
	if d := r.header.Get("Content-Disposition"); !strings.HasPrefix(d, "attachment;") || !strings.Contains(d, "filename*=utf-8''") {
		t.Errorf("Content-Disposition = %q", d)
	}

	// A picture shown as itself, and its thumbnail.
	r = admin.do("GET", "/api/v1/attachments/"+a.ID+"/preview", nil)
	if r.status != http.StatusOK || r.header.Get("Content-Type") != "image/png" || r.header.Get("X-Content-Type-Options") != "nosniff" ||
		!strings.Contains(r.header.Get("Content-Security-Policy"), "sandbox") {
		t.Errorf("preview: %d %v", r.status, r.header)
	}
	r = admin.do("GET", "/api/v1/attachments/"+a.ID+"/thumbnail", nil)
	if r.status != http.StatusOK || r.header.Get("Content-Type") != "image/png" || len(r.body) == 0 || len(r.body) > 64<<10 {
		t.Errorf("thumbnail: %d, %d bytes", r.status, len(r.body))
	}

	// The list, the record and the audit trail.
	var list struct {
		Items []attachmentView `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", subject, nil, &list)
	if len(list.Items) != 1 || list.Items[0].ID != a.ID {
		t.Fatalf("list %+v", list)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/attachments/"+a.ID, nil, &a)
	var logs struct {
		Items []struct {
			Action  string         `json:"action"`
			Details map[string]any `json:"details"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/audit?actionPrefix=doc_attachment.&limit=50", nil, &logs)
	var up, down int
	for _, e := range logs.Items {
		switch e.Action {
		case "doc_attachment.upload":
			up++
		case "doc_attachment.download":
			down++
		}
		if strings.Contains(strings.ToLower(toJSON(e.Details)), "rack") {
			t.Errorf("%s record holds the file name: %v", e.Action, e.Details)
		}
	}
	if up != 1 || down != 1 {
		t.Errorf("audit: %d uploads, %d downloads", up, down)
	}

	// A device's files, and their removal with the device.
	var dev string
	if err := h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), `INSERT INTO devices (organization_id, site_id, name, platform, agent_last_seen_at, agent_public_key, enrolled_at)
			VALUES ($1, $2, 'db-01', 'linux', now(), sha256('db-01'::bytea), now()) RETURNING id`, acme, hq.ID).Scan(&dev)
	}); err != nil {
		t.Fatal(err)
	}
	var df attachmentView
	r = admin.do("POST", "/api/v1/attachments?subject=device:"+dev, nil, rawBody("notes.txt", []byte("notes")))
	if r.status != http.StatusCreated {
		t.Fatalf("device upload: %d %s", r.status, r.body)
	}
	r.decode(t, &df)
	if df.Subject != "device" {
		t.Fatalf("device file %+v", df)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/attachments?subject=device:"+dev, nil, &list)
	if len(list.Items) != 1 || list.Items[0].ID != df.ID {
		t.Fatalf("device list %+v", list)
	}
	if r = admin.do("DELETE", "/api/v1/devices/"+dev, nil); r.status >= 300 {
		t.Fatalf("removal: %d %s", r.status, r.body)
	}
	wantStatus(t, admin.do("GET", "/api/v1/attachments/"+df.ID, nil), http.StatusNotFound, "")

	// Refusals: a kind of file, a subject, an empty file, a size, a name.
	wantStatus(t, admin.do("POST", subject, nil, rawBody("run.exe", []byte("MZ"))), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", subject, nil, rawBody("empty.txt", nil)), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/attachments?subject=nonsense", nil, rawBody("a.txt", []byte("a"))), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/attachments?subject=site:"+hq.ID, nil, func(r *http.Request) {
		rawBody("a.txt", []byte("a"))(r)
		r.Header.Set("X-File-Name", "%ff")
	}), http.StatusUnprocessableEntity, "validation_failed")
	big := bytes.Repeat([]byte("a"), 25<<20+1)
	wantStatus(t, admin.do("POST", subject, nil, rawBody("big.txt", big)), http.StatusRequestEntityTooLarge, "file_too_large")
	wantStatus(t, admin.do("GET", "/api/v1/attachments/00000000-0000-4000-8000-000000000000/content", nil), http.StatusNotFound, "")
	wantStatus(t, admin.do("GET", subject+"&deleted=maybe", nil), http.StatusUnprocessableEntity, "validation_failed")

	// Trash, restore, the usage and the quota.
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/attachments/"+a.ID, nil, nil)
	wantStatus(t, admin.do("GET", "/api/v1/attachments/"+a.ID+"/content", nil), http.StatusNotFound, "")
	admin.expect(http.StatusOK, "GET", subject+"&deleted=true", nil, &list)
	if len(list.Items) != 1 {
		t.Fatalf("trash %+v", list)
	}
	admin.expect(http.StatusNoContent, "POST", "/api/v1/attachments/"+a.ID+"/restore", nil, nil)
	var u struct {
		UsedBytes  int64 `json:"usedBytes"`
		QuotaBytes int64 `json:"quotaBytes"`
		Deployment *struct {
			LimitBytes int64 `json:"limitBytes"`
		} `json:"deployment"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/organizations/"+acme+"/documentation/usage", nil, &u)
	if u.UsedBytes <= int64(pb.Len()) || u.QuotaBytes != 1<<30 || u.Deployment == nil || u.Deployment.LimitBytes != 20<<30 {
		t.Fatalf("usage %+v", u)
	}
	admin.expect(http.StatusNoContent, "PUT", "/api/v1/organizations/"+acme+"/documentation/quota", map[string]int64{"quotaBytes": 10}, nil)
	wantStatus(t, admin.do("POST", subject, nil, rawBody("more.txt", []byte("more"))), http.StatusConflict, "quota_exceeded")
	admin.expect(http.StatusNoContent, "PUT", "/api/v1/documentation/storage-limit", map[string]int64{"limitBytes": 5}, nil)
	admin.expect(http.StatusNoContent, "PUT", "/api/v1/organizations/"+acme+"/documentation/quota", map[string]int64{"quotaBytes": 1 << 30}, nil)
	wantStatus(t, admin.do("POST", subject, nil, rawBody("more.txt", []byte("more"))), http.StatusConflict, "storage_full")
	wantStatus(t, admin.do("PUT", "/api/v1/documentation/storage-limit", map[string]int64{"limitBytes": -1}), http.StatusUnprocessableEntity, "validation_failed")
}

func toJSON(v any) string {
	b, _ := json.Marshal(v)
	return string(b)
}
