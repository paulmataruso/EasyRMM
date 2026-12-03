//go:build integration

package docs_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"image"
	"image/color"
	"image/png"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func (e *env) super() *pgx.Conn {
	e.t.Helper()
	c, err := pgx.Connect(e.ctx, e.superDSN)
	if err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(func() { _ = c.Close(context.Background()) })
	return c
}

func (e *env) asset(site uuid.UUID, org uuid.UUID) uuid.UUID {
	e.t.Helper()
	var id uuid.UUID
	if err := e.super().QueryRow(e.ctx, `INSERT INTO assets (organization_id, site_id, name) VALUES ($1, $2, 'Router') RETURNING id`, org, site).Scan(&id); err != nil {
		e.t.Fatal(err)
	}
	return id
}

func pngBytes(w, h int) []byte {
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := range h {
		for x := range w {
			img.Set(x, y, color.NRGBA{uint8(x), uint8(y), 90, 255})
		}
	}
	var b bytes.Buffer
	_ = png.Encode(&b, img)
	return b.Bytes()
}

func (e *env) upload(c access.Caller, kind string, id uuid.UUID, name string, body []byte, replaces *uuid.UUID) (*docs.Attachment, error) {
	e.t.Helper()
	t, err := e.svc.UploadTarget(e.ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	rel, err := e.svc.AcquireUpload(c)
	if err != nil {
		return nil, err
	}
	defer rel()
	return e.svc.Upload(e.ctx, c, t, url.PathEscape(name), body, replaces)
}

func (e *env) mustUpload(c access.Caller, kind string, id uuid.UUID, name string, body []byte) *docs.Attachment {
	e.t.Helper()
	a, err := e.upload(c, kind, id, name, body, nil)
	if err != nil {
		e.t.Fatalf("upload %s: %v", name, err)
	}
	return a
}

func (e *env) download(c access.Caller, id uuid.UUID, preview bool) ([]byte, error) {
	var out bytes.Buffer
	st, err := e.svc.Open(e.ctx, c, id, preview)
	if err != nil {
		return nil, err
	}
	defer st.Close()
	err = st.Copy(e.ctx, &out)
	return out.Bytes(), err
}

func TestAttachmentRoundTrip(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	asset := e.asset(e.hq, e.acme)

	// A file of three chunks, to an asset, a site and the organization.
	big := bytes.Repeat([]byte("line of a configuration file\n"), 100_000)
	for _, tc := range []struct {
		kind string
		id   uuid.UUID
	}{{docs.SubjectAsset, asset}, {docs.SubjectSite, e.hq}, {docs.SubjectOrganization, e.acme}} {
		start := time.Now()
		a := e.mustUpload(admin, tc.kind, tc.id, "router.conf", big)
		if a.Subject != tc.kind || a.Size != int64(len(big)) || a.ContentType != "text/plain" {
			t.Fatalf("%s attachment: %+v", tc.kind, a)
		}
		if time.Since(start) > 10*time.Second {
			t.Errorf("a 2.8 MB upload took %v", time.Since(start))
		}
		got, err := e.download(admin, a.ID, false)
		if err != nil || !bytes.Equal(got, big) {
			t.Fatalf("%s download: %d bytes, %v", tc.kind, len(got), err)
		}
		list, err := e.svc.ListAttachments(e.ctx, admin, tc.kind, tc.id, false)
		if err != nil || len(list) != 1 || list[0].ID != a.ID || !list[0].CanManage {
			t.Fatalf("%s list: %+v %v", tc.kind, list, err)
		}
	}
	if n := e.count(`SELECT max(chunk_count) FROM doc_attachments`); n != 3 {
		t.Errorf("chunks = %d, want 3", n)
	}
	// Usage counts every file once, and the deployment's total agrees.
	u, err := e.svc.GetUsage(e.ctx, admin, e.acme)
	if err != nil || u.UsedBytes != 3*int64(len(big)) || u.QuotaBytes != docs.DefaultQuotaBytes || u.Deployment != nil {
		t.Fatalf("usage = %+v %v", u, err)
	}
	if n := e.count(`SELECT used_bytes FROM doc_storage_total`); int64(n) != u.UsedBytes {
		t.Errorf("deployment total = %d, want %d", n, u.UsedBytes)
	}

	// Downloads are recorded, uploads too, with identifiers and no names.
	if n := len(e.entries("doc_attachment.download")); n != 3 {
		t.Errorf("%d download records, want 3", n)
	}
	for _, en := range e.entries("doc_attachment.") {
		for k, v := range en.Details {
			if s, ok := v.(string); ok && strings.Contains(s, "router") {
				t.Errorf("%s record holds the file name in %s", en.Action, k)
			}
		}
	}
}

func TestAttachmentThumbnailAndPreview(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	img := pngBytes(1000, 400)
	a := e.mustUpload(admin, docs.SubjectSite, e.hq, "rack.png", img)
	if !a.HasThumbnail || !a.Previewable {
		t.Fatalf("attachment = %+v", a)
	}
	th, err := e.svc.Thumbnail(e.ctx, admin, a.ID)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := png.DecodeConfig(bytes.NewReader(th))
	if err != nil || cfg.Width != 256 || cfg.Height != 102 || len(th) > 64<<10 {
		t.Fatalf("thumbnail = %v %v (%d bytes)", cfg, err, len(th))
	}
	// A preview sends the picture and is not recorded.
	got, err := e.download(admin, a.ID, true)
	if err != nil || !bytes.Equal(got, img) {
		t.Fatalf("preview: %v", err)
	}
	if n := len(e.entries("doc_attachment.download")); n != 0 {
		t.Errorf("a preview was recorded as a download (%d)", n)
	}
	// Only pictures preview; a text file has no thumbnail.
	txt := e.mustUpload(admin, docs.SubjectSite, e.hq, "notes.txt", []byte("hello"))
	if _, err := e.download(admin, txt.ID, true); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("previewing text: %v", err)
	}
	if _, err := e.svc.Thumbnail(e.ctx, admin, txt.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("thumbnail of text: %v", err)
	}
}

func TestAttachmentRefusals(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	for _, tc := range []struct {
		name, why string
		body      []byte
	}{
		{"page.html", "html", []byte("<html></html>")},
		{"run.exe", "exe", []byte("MZ\x90\x00")},
		{"bundle.zip", "zip", []byte("PK\x03\x04")},
		{"fake.png", "text called png", []byte("just words")},
		{"fake.pdf", "no pdf header", []byte("hello")},
		{"fake.docx", "zip without word", func() []byte { return []byte("PK\x03\x04junk") }()},
		{"binary.txt", "NUL in text", []byte("a\x00b")},
		{"latin.txt", "invalid UTF-8", []byte{0xff, 0xfe, 'a'}},
		{"empty.txt", "empty", nil},
	} {
		_, err := e.upload(admin, docs.SubjectOrganization, e.acme, tc.name, tc.body, nil)
		var ae *apperr.Error
		if !errors.As(err, &ae) || ae.Kind != apperr.KindInvalid {
			t.Errorf("%s (%s): err = %v, want a validation error", tc.name, tc.why, err)
		}
	}
	if n := e.count(`SELECT count(*) FROM doc_attachments`); n != 0 {
		t.Errorf("%d refused files were stored", n)
	}
	// A Markdown file that begins with an HTML comment is allowed.
	e.mustUpload(admin, docs.SubjectOrganization, e.acme, "readme.md", []byte("<!-- note -->\n# Title\n"))
	// A name with a path and dots is cleaned.
	a := e.mustUpload(admin, docs.SubjectOrganization, e.acme, "..\\..\\evil/ .. notes.txt", []byte("x"))
	if a.Name != "notes.txt" {
		t.Errorf("name = %q", a.Name)
	}
}

func TestAttachmentPermissionsAndScope(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	ro := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	other := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})
	hqTech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.hq})
	a := e.mustUpload(admin, docs.SubjectSite, e.hq, "diagram.drawio", []byte("<mxfile></mxfile>"))
	org := e.mustUpload(admin, docs.SubjectOrganization, e.acme, "contract.txt", []byte("terms"))
	branchFile := e.mustUpload(admin, docs.SubjectSite, e.branch, "branch.txt", []byte("b"))

	// Read-only people read and cannot write.
	if _, err := e.download(ro, a.ID, false); err != nil {
		t.Errorf("read-only download: %v", err)
	}
	if _, err := e.upload(ro, docs.SubjectSite, e.hq, "x.txt", []byte("x"), nil); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("read-only upload: %v", err)
	}
	if err := e.svc.DeleteAttachment(e.ctx, ro, a.ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("read-only delete: %v", err)
	}
	// Another organization sees nothing: not found, and no record.
	if _, err := e.download(other, a.ID, false); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("other organization's download: %v", err)
	}
	if _, err := e.upload(other, docs.SubjectSite, e.hq, "x.txt", []byte("x"), nil); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("other organization's upload: %v", err)
	}
	if n := len(e.entries("doc_attachment.download")); n != 1 {
		t.Errorf("%d download records, want 1", n)
	}
	// A site-scoped technician works at their site only, not at the
	// organization's level or another site.
	if _, err := e.upload(hqTech, docs.SubjectSite, e.hq, "y.txt", []byte("y"), nil); err != nil {
		t.Errorf("site upload: %v", err)
	}
	if _, err := e.download(hqTech, org.ID, false); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("organization's file from a site-scoped person: %v", err)
	}
	if _, err := e.download(hqTech, branchFile.ID, false); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another site's file: %v", err)
	}
	// The usage row a site-scoped upload changed is the organization's.
	if n := e.count(`SELECT used_bytes FROM doc_storage_usage WHERE organization_id = '` + e.acme.String() + `'`); n == 0 {
		t.Error("usage was not counted")
	}
}

func TestAttachmentVersionsAndTrash(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	v1 := e.mustUpload(admin, docs.SubjectSite, e.hq, "plan.txt", []byte("one"))
	v2, err := e.upload(admin, docs.SubjectSite, e.hq, "plan.txt", []byte("two"), &v1.ID)
	if err != nil || v2.ReplacesID == nil || *v2.ReplacesID != v1.ID {
		t.Fatalf("v2 = %+v %v", v2, err)
	}
	list, _ := e.svc.ListAttachments(e.ctx, admin, docs.SubjectSite, e.hq, false)
	if len(list) != 2 {
		t.Fatalf("list = %d", len(list))
	}
	for _, a := range list {
		if a.Superseded != (a.ID == v1.ID) {
			t.Errorf("%s superseded = %v", a.ID, a.Superseded)
		}
	}
	// A new version of a file at another subject is refused.
	if _, err := e.upload(admin, docs.SubjectOrganization, e.acme, "plan.txt", []byte("x"), &v1.ID); err == nil {
		t.Error("replaced a file of another subject")
	}

	// Deleting moves it to the trash; it no longer downloads, and restore
	// brings it back. Usage is unchanged until the trash is purged.
	before, _ := e.svc.GetUsage(e.ctx, admin, e.acme)
	if err := e.svc.DeleteAttachment(e.ctx, admin, v1.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := e.download(admin, v1.ID, false); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("download from the trash: %v", err)
	}
	trash, _ := e.svc.ListAttachments(e.ctx, admin, docs.SubjectSite, e.hq, true)
	if len(trash) != 1 || trash[0].ID != v1.ID {
		t.Fatalf("trash = %+v", trash)
	}
	if err := e.svc.DeleteAttachment(e.ctx, admin, v1.ID); err == nil {
		t.Error("deleted twice")
	}
	if after, _ := e.svc.GetUsage(e.ctx, admin, e.acme); after.UsedBytes != before.UsedBytes {
		t.Errorf("usage changed on delete: %d to %d", before.UsedBytes, after.UsedBytes)
	}
	if err := e.svc.RestoreAttachment(e.ctx, admin, v1.ID); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.DeleteAttachment(e.ctx, admin, v1.ID); err != nil {
		t.Fatal(err)
	}

	// Past 30 days the purge removes the file, its chunks, and its usage.
	if err := e.svc.PurgeAttachments(e.ctx); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM doc_attachments WHERE id = '` + v1.ID.String() + `'`); n != 1 {
		t.Fatal("purged within 30 days")
	}
	if _, err := e.super().Exec(e.ctx, `UPDATE doc_attachments SET deleted_at = now() - interval '31 days' WHERE id = $1`, v1.ID); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.PurgeAttachments(e.ctx); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM doc_attachment_chunks WHERE attachment_id = '` + v1.ID.String() + `'`); n != 0 {
		t.Errorf("%d chunks left", n)
	}
	after, _ := e.svc.GetUsage(e.ctx, admin, e.acme)
	if after.UsedBytes != before.UsedBytes-3 {
		t.Errorf("usage after purge = %d, want %d", after.UsedBytes, before.UsedBytes-3)
	}
	if n := e.count(`SELECT used_bytes FROM doc_storage_total`); int64(n) != after.UsedBytes {
		t.Errorf("deployment total = %d", n)
	}
	if n := len(e.entries("doc_attachment.purge")); n != 1 {
		t.Errorf("%d purge records", n)
	}
}

func TestAttachmentQuotas(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	root := e.caller(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	if err := e.svc.SetQuota(e.ctx, admin, e.acme, 100); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("an organization administrator set a quota: %v", err)
	}
	if err := e.svc.SetQuota(e.ctx, root, e.acme, 100); err != nil {
		t.Fatal(err)
	}
	e.mustUpload(admin, docs.SubjectSite, e.hq, "a.txt", bytes.Repeat([]byte("a"), 80))
	_, err := e.upload(admin, docs.SubjectSite, e.hq, "b.txt", bytes.Repeat([]byte("b"), 80), nil)
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Code != "quota_exceeded" {
		t.Fatalf("over the quota: %v", err)
	}
	if n := e.count(`SELECT count(*) FROM doc_attachments`); n != 1 {
		t.Errorf("%d files after a refusal", n)
	}
	// Another organization has a quota of its own.
	gx := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})
	e.mustUpload(gx, docs.SubjectSite, e.plant, "c.txt", bytes.Repeat([]byte("c"), 80))

	// The deployment's limit stops everyone.
	if err := e.svc.SetQuota(e.ctx, root, e.globex, 1<<30); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.SetStorageLimit(e.ctx, root, 100); err != nil {
		t.Fatal(err)
	}
	_, err = e.upload(gx, docs.SubjectSite, e.plant, "d.txt", []byte("d"), nil)
	if !errors.As(err, &ae) || ae.Code != "storage_full" {
		t.Fatalf("over the deployment's limit: %v", err)
	}
	u, _ := e.svc.GetUsage(e.ctx, root, e.acme)
	if u.Deployment == nil || u.Deployment.LimitBytes != 100 || u.Deployment.UsedBytes != 160 {
		t.Errorf("deployment usage = %+v", u.Deployment)
	}
	if n := len(e.entries("organization.documentation_quota_update")) + len(e.entries("settings.documentation_limit_update")); n != 3 {
		t.Errorf("%d quota records, want 3", n)
	}
}

// Two uploads that each fit but not together: the usage row is locked, so
// only one passes.
func TestAttachmentQuotaRace(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	root := e.caller(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	if err := e.svc.SetQuota(e.ctx, root, e.acme, 150); err != nil {
		t.Fatal(err)
	}
	errs := make(chan error, 4)
	for i := range 4 {
		go func() {
			_, err := e.upload(admin, docs.SubjectSite, e.hq, "f"+string(rune('a'+i))+".txt", bytes.Repeat([]byte("x"), 100), nil)
			errs <- err
		}()
	}
	var ok int
	for range 4 {
		if err := <-errs; err == nil {
			ok++
		}
	}
	if ok != 1 {
		t.Errorf("%d uploads passed a quota that holds one", ok)
	}
}

func TestAttachmentSlots(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	var rels []func()
	for range 2 {
		rel, err := e.svc.AcquireUpload(admin)
		if err != nil {
			t.Fatal(err)
		}
		rels = append(rels, rel)
	}
	_, err := e.svc.AcquireUpload(admin)
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Kind != apperr.KindTooMany {
		t.Fatalf("a third upload for one person: %v", err)
	}
	rels[0]()
	rels[0]() // releasing twice frees one slot only
	last, err := e.svc.AcquireUpload(admin)
	if err != nil {
		t.Errorf("after a release: %v", err)
	}
	if _, err := e.svc.AcquireUpload(admin); err == nil {
		t.Error("releasing twice freed two slots")
	}
	rels[1]()
	last()
	// Four downloads for one person; the fifth waits for a free slot.
	a := e.mustUpload(admin, docs.SubjectSite, e.hq, "n.txt", []byte("n"))
	var streams []*docs.Stream
	for range 4 {
		st, err := e.svc.Open(e.ctx, admin, a.ID, false)
		if err != nil {
			t.Fatal(err)
		}
		streams = append(streams, st)
	}
	if _, err := e.svc.Open(e.ctx, admin, a.ID, false); !errors.As(err, &ae) || ae.Kind != apperr.KindTooMany {
		t.Fatalf("a fifth download: %v", err)
	}
	streams[0].Close()
	st, err := e.svc.Open(e.ctx, admin, a.ID, false)
	if err != nil {
		t.Fatal(err)
	}
	st.Close()
	for _, s := range streams[1:] {
		s.Close()
	}
}

// A slow client holds no transaction, no connection and not the audit
// log's lock while it reads.
func TestAttachmentStreamHoldsNothing(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	a := e.mustUpload(admin, docs.SubjectSite, e.hq, "big.log", bytes.Repeat([]byte("0123456789abcdef\n"), 200_000))
	st, err := e.svc.Open(e.ctx, admin, a.ID, false)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	super := e.super()
	var checks int
	w := writerFunc(func(p []byte) (int, error) {
		checks++
		var open int
		if err := super.QueryRow(e.ctx, `SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()
			AND pid <> pg_backend_pid() AND state LIKE 'idle in transaction%'`).Scan(&open); err != nil {
			t.Fatal(err)
		}
		if open != 0 {
			t.Errorf("%d transactions open while a chunk is being sent", open)
		}
		// The audit log still takes a record at once.
		ctx, cancel := context.WithTimeout(e.ctx, 3*time.Second)
		defer cancel()
		if err := e.audit.Record(ctx, auditEvent(e.acme)); err != nil {
			t.Errorf("the audit log was held: %v", err)
		}
		return len(p), nil
	})
	if err := st.Copy(e.ctx, w); err != nil {
		t.Fatal(err)
	}
	if checks != 4 {
		t.Errorf("%d chunks, want 4", checks)
	}
}

func TestAttachmentCorruptionIsNotCompleted(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	body := bytes.Repeat([]byte("z"), 2*docs.ChunkSize+10)
	good := e.mustUpload(admin, docs.SubjectSite, e.hq, "good.txt", body)
	miss := e.mustUpload(admin, docs.SubjectSite, e.hq, "miss.txt", body)
	bad := e.mustUpload(admin, docs.SubjectSite, e.hq, "bad.txt", body)
	if _, err := e.super().Exec(e.ctx, `DELETE FROM doc_attachment_chunks WHERE attachment_id = $1 AND seq = 1`, miss.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := e.super().Exec(e.ctx, `UPDATE doc_attachment_chunks SET data = decode('00', 'hex') WHERE attachment_id = $1 AND seq = 2`, bad.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := e.download(admin, good.ID, false); err != nil {
		t.Fatal(err)
	}
	for _, id := range []uuid.UUID{miss.ID, bad.ID} {
		got, err := e.download(admin, id, false)
		if !errors.Is(err, docs.ErrCorrupt) {
			t.Errorf("%s: err = %v", id, err)
		}
		if len(got) >= len(body) {
			t.Errorf("%s: all %d bytes were sent", id, len(got))
		}
		if len(got) != 0 && len(got) != 2*docs.ChunkSize && len(got) != docs.ChunkSize {
			t.Errorf("%s: %d bytes sent", id, len(got))
		}
	}
}

func TestAttachmentsCountedWithTheSite(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	asset := e.asset(e.branch, e.acme)
	e.mustUpload(admin, docs.SubjectSite, e.branch, "a.txt", []byte("aaaa"))
	e.mustUpload(admin, docs.SubjectAsset, asset, "b.txt", []byte("bb"))
	e.mustUpload(admin, docs.SubjectOrganization, e.acme, "c.txt", []byte("c"))
	err := e.db.ReadTx(e.ctx, admin.Scope, func(tx pgx.Tx) error {
		site, err := docs.SiteCounts(e.ctx, tx, e.branch)
		if err != nil || site["attachments"] != 2 {
			t.Errorf("site counts = %v %v", site, err)
		}
		org, err := docs.OrganizationCounts(e.ctx, tx, e.acme)
		if err != nil || org["attachments"] != 1 {
			t.Errorf("organization counts = %v %v", org, err)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	// Deleting the site takes its files and their usage with it.
	if _, err := e.super().Exec(e.ctx, `DELETE FROM sites WHERE id = $1`, e.branch); err != nil {
		t.Fatal(err)
	}
	u, _ := e.svc.GetUsage(e.ctx, admin, e.acme)
	if u.UsedBytes != 1 {
		t.Errorf("usage after the site went = %d, want 1", u.UsedBytes)
	}
	if n := e.count(`SELECT used_bytes FROM doc_storage_total`); n != 1 {
		t.Errorf("total after the site went = %d", n)
	}
}

func TestAttachmentHashStored(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	a := e.mustUpload(admin, docs.SubjectOrganization, e.acme, "x.txt", []byte("hello"))
	want := sha256.Sum256([]byte("hello"))
	var got []byte
	if err := e.super().QueryRow(e.ctx, `SELECT sha256 FROM doc_attachments WHERE id = $1`, a.ID).Scan(&got); err != nil || !bytes.Equal(got, want[:]) {
		t.Errorf("sha256 = %x %v", got, err)
	}
}

type writerFunc func(p []byte) (int, error)

func (f writerFunc) Write(p []byte) (int, error) { return f(p) }

func auditEvent(org uuid.UUID) audit.Event {
	return audit.Event{Actor: audit.Actor{Type: audit.ActorSystem, Label: "test"}, Action: "doc_attachment.probe",
		Outcome: audit.Success, OrganizationID: org, TargetType: "organization", TargetID: org.String()}
}
