package docs

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Attachments (ADR-0066, slice 3) are files kept in PostgreSQL, in chunks
// of 1 MiB beside a metadata row. They belong to a device, an asset, a page,
// a site or the organization, are immutable (a new version is a new upload that names the
// one it replaces) and are served only as downloads.
//
// An upload is received whole before any transaction begins. A download
// writes its audit record in a short transaction of its own, commits, and
// then streams with no transaction open between chunks: a slow client holds
// no connection, no lock and not the audit log's.

// Limits on attachments, per ADR-0066.
const (
	DefaultQuotaBytes   int64 = 1 << 30
	DefaultStorageLimit int64 = 20 << 30
	// StorageLimitSetting holds the deployment's limit, in bytes.
	StorageLimitSetting = "doc.storage_limit_bytes"
	// TrashDays is how long a deleted attachment stays in the trash.
	TrashDays = 30

	uploadsPerProcess = 4
	uploadsPerPerson  = 2
	readsPerProcess   = 16
	readsPerPerson    = 4
)

// Subject kinds an attachment can belong to.
const (
	SubjectOrganization = "organization"
	SubjectSite         = "site"
	SubjectAsset        = "asset"
	SubjectPage         = "page"
	SubjectDevice       = "device"
)

// Attachment is one stored file's metadata. The content is read through
// Open, the thumbnail through Thumbnail.
type Attachment struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"organizationId"`
	SiteID         *uuid.UUID `json:"siteId"`
	AssetID        *uuid.UUID `json:"assetId"`
	PageID         *uuid.UUID `json:"pageId"`
	DeviceID       *uuid.UUID `json:"deviceId"`
	Subject        string     `json:"subject"`
	Name           string     `json:"name"`
	ContentType    string     `json:"contentType"`
	Size           int64      `json:"size"`
	HasThumbnail   bool       `json:"hasThumbnail"`
	Previewable    bool       `json:"previewable"`
	ReplacesID     *uuid.UUID `json:"replacesId"`
	// Superseded is true when a newer version replaces this one.
	Superseded bool       `json:"superseded"`
	UploadedBy string     `json:"uploadedBy"`
	UploadedAt time.Time  `json:"uploadedAt"`
	DeletedAt  *time.Time `json:"deletedAt,omitempty"`
	CanManage  bool       `json:"canManage"`

	chunks int
	sha    []byte
}

// Target is where an upload goes, once the caller's right to put a file
// there is checked.
type Target struct {
	Kind           string
	OrganizationID uuid.UUID
	SiteID         *uuid.UUID
	AssetID        *uuid.UUID
	PageID         *uuid.UUID
	DeviceID       *uuid.UUID
	subjectID      uuid.UUID
}

// slots bounds how many of something run at once, in all and per person.
type slots struct {
	mu        sync.Mutex
	total     int
	perPerson int
	active    int
	people    map[uuid.UUID]int
}

func newSlots(total, perPerson int) *slots {
	return &slots{total: total, perPerson: perPerson, people: map[uuid.UUID]int{}}
}

// take reserves a slot, or reports that none is free.
func (s *slots) take(person uuid.UUID) (release func(), ok bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.active >= s.total || s.people[person] >= s.perPerson {
		return nil, false
	}
	s.active++
	s.people[person]++
	var once sync.Once
	return func() {
		once.Do(func() {
			s.mu.Lock()
			defer s.mu.Unlock()
			s.active--
			if s.people[person]--; s.people[person] <= 0 {
				delete(s.people, person)
			}
		})
	}, true
}

// attachState is the service's limits, kept apart from its database.
type attachState struct {
	uploads, reads *slots
	log            *slog.Logger
}

func newAttachState() attachState {
	return attachState{uploads: newSlots(uploadsPerProcess, uploadsPerPerson), reads: newSlots(readsPerProcess, readsPerPerson),
		log: slog.Default()}
}

func busy(what string) error {
	return apperr.TooMany("busy", "Too many "+what+" are running. Try again in a moment.", 5*time.Second)
}

// ParseSubject reads "device:{id}", "asset:{id}", "page:{id}", "site:{id}" or "organization:{id}".
func ParseSubject(s string) (kind string, id uuid.UUID, err error) {
	k, v, ok := strings.Cut(s, ":")
	if !ok || (k != SubjectOrganization && k != SubjectSite && k != SubjectAsset && k != SubjectPage && k != SubjectDevice) {
		return "", uuid.Nil, apperr.Invalid("subject", "Use device:ID, asset:ID, page:ID, site:ID or organization:ID.")
	}
	id, err = uuid.Parse(v)
	if err != nil {
		return "", uuid.Nil, apperr.Invalid("subject", "The ID is not valid.")
	}
	return k, id, nil
}

// UploadTarget finds where an upload goes and checks that the caller may
// manage documentation there. A subject the caller cannot see is not found.
// It runs before the body is read, so that a refused upload costs nothing.
func (s *Service) UploadTarget(ctx context.Context, c access.Caller, kind string, id uuid.UUID) (*Target, error) {
	t := &Target{Kind: kind, subjectID: id}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		switch kind {
		case SubjectOrganization:
			t.OrganizationID = id
			return tx.QueryRow(ctx, `SELECT id FROM organizations WHERE id = $1`, id).Scan(&t.OrganizationID)
		case SubjectSite:
			t.SiteID = &id
			return tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, id).Scan(&t.OrganizationID)
		case SubjectPage:
			t.PageID = &id
			var deleted *time.Time
			if err := tx.QueryRow(ctx, `SELECT organization_id, site_id, deleted_at FROM doc_pages WHERE id = $1`, id).Scan(&t.OrganizationID, &t.SiteID, &deleted); err != nil {
				return err
			}
			if deleted != nil {
				return pgx.ErrNoRows
			}
			return nil
		case SubjectDevice:
			t.DeviceID = &id
			return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, id).Scan(&t.OrganizationID, &t.SiteID)
		default:
			var site uuid.UUID
			t.AssetID = &id
			if err := tx.QueryRow(ctx, `SELECT organization_id, site_id FROM assets WHERE id = $1`, id).Scan(&t.OrganizationID, &site); err != nil {
				return err
			}
			t.SiteID = &site
			return nil
		}
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, level(t.OrganizationID, t.SiteID)); err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, level(t.OrganizationID, t.SiteID)); err != nil {
		return nil, err
	}
	return t, nil
}

// AcquireUpload reserves one of the process's upload slots (four) and the
// caller's (two), since an upload is held in memory until it is stored. The
// release function must be called when the upload ends.
func (s *Service) AcquireUpload(c access.Caller) (func(), error) {
	rel, ok := s.attach.uploads.take(c.Actor.ID)
	if !ok {
		return nil, busy("uploads")
	}
	return rel, nil
}

// Upload stores a file received in full: it checks the name and the type,
// makes the thumbnail and the hash while no connection is held, and then
// writes in one short transaction, with the organization's usage row locked
// so that two uploads cannot both pass the quota, and the audit record
// last, so that the audit log's lock is held only from the append to the
// commit. replaces, when given, names the attachment of the same subject
// that this one is a new version of.
func (s *Service) Upload(ctx context.Context, c access.Caller, t *Target, rawName string, body []byte, replaces *uuid.UUID) (*Attachment, error) {
	if len(body) > MaxAttachmentSize {
		return nil, apperr.Invalid("file", "The file is larger than 25 MiB.")
	}
	name, err := CleanFileName(rawName)
	if err != nil {
		return nil, apperr.Invalid("file", "The file name is not valid: "+strings.TrimPrefix(err.Error(), "the file name is ")+".")
	}
	ct, err := CheckAttachment(name, body)
	if err != nil {
		return nil, apperr.Invalid("file", "Cannot store this file: "+err.Error()+".")
	}
	thumb := Thumbnail(ct, body)
	sum := sha256.Sum256(body)
	size := int64(len(body)) + int64(len(thumb))
	chunks := (len(body) + ChunkSize - 1) / ChunkSize

	var id uuid.UUID
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := s.checkQuota(ctx, tx, t.OrganizationID, size); err != nil {
			return err
		}
		if replaces != nil {
			var ok bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM doc_attachments WHERE id = $1 AND organization_id = $2
				AND site_id IS NOT DISTINCT FROM $3 AND asset_id IS NOT DISTINCT FROM $4 AND page_id IS NOT DISTINCT FROM $5 AND device_id IS NOT DISTINCT FROM $6 AND deleted_at IS NULL)`,
				*replaces, t.OrganizationID, t.SiteID, t.AssetID, t.PageID, t.DeviceID).Scan(&ok); err != nil {
				return err
			}
			if !ok {
				return apperr.Invalid("replaces", "The file to replace is not one of this subject's files.")
			}
		}
		if err := tx.QueryRow(ctx, `INSERT INTO doc_attachments (organization_id, site_id, asset_id, page_id, device_id, name, content_type, size_bytes, sha256,
			chunk_count, thumbnail, replaces_id, uploaded_by) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13) RETURNING id`,
			t.OrganizationID, t.SiteID, t.AssetID, t.PageID, t.DeviceID, name, ct, len(body), sum[:], chunks, thumb, replaces, nullID(c.Actor.ID)).Scan(&id); err != nil {
			return err
		}
		for i := range chunks {
			end := min((i+1)*ChunkSize, len(body))
			if _, err := tx.Exec(ctx, `INSERT INTO doc_attachment_chunks (attachment_id, organization_id, seq, data) VALUES ($1, $2, $3, $4)`,
				id, t.OrganizationID, i, body[i*ChunkSize:end]); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, `UPDATE doc_storage_usage SET used_bytes = used_bytes + $2 WHERE organization_id = $1`, t.OrganizationID, size); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE doc_storage_total SET used_bytes = used_bytes + $1`, size); err != nil {
			return err
		}
		d := map[string]any{"subject": t.Kind + ":" + t.subjectID.String(), "contentType": ct, "size": len(body)}
		if replaces != nil {
			d["replacesId"] = replaces.String()
		}
		return s.audit.Write(ctx, tx, attachmentEvent(c, "doc_attachment.upload", t.OrganizationID, t.SiteID, id, d))
	})
	if err != nil {
		return nil, err
	}
	s.noticeAfterWrite(ctx, t.OrganizationID)
	return s.GetAttachment(ctx, c, id)
}

// PageQuotaPercent is how far past its quota an organization's pages may go:
// a body is at most 256 KiB, so saves go on until 110% and are then refused,
// where an upload is refused at 100% (ADR-0066, quotas).
const PageQuotaPercent = 110

// checkQuota locks the organization's usage and the deployment's total, in
// that order, and refuses an upload of size bytes that would pass either
// limit.
func (s *Service) checkQuota(ctx context.Context, tx pgx.Tx, org uuid.UUID, size int64) error {
	return s.checkQuotaFor(ctx, tx, org, size, false)
}

// checkPageQuota is checkQuota for a page's save: allowed on to 110% of the
// organization's quota, and not refused by the deployment's limit, which
// holds back attachments only.
func (s *Service) checkPageQuota(ctx context.Context, tx pgx.Tx, org uuid.UUID, size int64) error {
	return s.checkQuotaFor(ctx, tx, org, size, true)
}

func (s *Service) checkQuotaFor(ctx context.Context, tx pgx.Tx, org uuid.UUID, size int64, page bool) error {
	if _, err := tx.Exec(ctx, `INSERT INTO doc_storage_usage (organization_id) VALUES ($1) ON CONFLICT DO NOTHING`, org); err != nil {
		return err
	}
	var quota, used, total int64
	if err := tx.QueryRow(ctx, `SELECT quota_bytes, used_bytes FROM doc_storage_usage WHERE organization_id = $1 FOR UPDATE`, org).Scan(&quota, &used); err != nil {
		return err
	}
	if err := tx.QueryRow(ctx, `SELECT used_bytes FROM doc_storage_total FOR UPDATE`).Scan(&total); err != nil {
		return err
	}
	limit, err := storageLimit(ctx, tx)
	if err != nil {
		return err
	}
	if !page && total+size > limit {
		return apperr.Conflict("storage_full", "This server's documentation storage is full. Ask a Super Administrator to raise the limit or free space.")
	}
	if page {
		// quota * 110 / 100 without overflow on a very large quota.
		if over := quota/100*PageQuotaPercent + quota%100*PageQuotaPercent/100; used+size > over {
			return apperr.Conflict("quota_exceeded", "This organization's documentation storage is over its limit, so pages cannot be saved. Empty the trash, redact old versions, delete files, or ask a Super Administrator to raise the quota.")
		}
		return nil
	}
	if used+size > quota {
		return apperr.Conflict("quota_exceeded", "This organization's documentation storage is full. Delete files, empty the trash, or ask a Super Administrator to raise the quota.")
	}
	return nil
}

func storageLimit(ctx context.Context, tx pgx.Tx) (int64, error) {
	var raw []byte
	err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, StorageLimitSetting).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return DefaultStorageLimit, nil
	}
	if err != nil {
		return 0, err
	}
	var n int64
	if json.Unmarshal(raw, &n) != nil || n < 0 {
		return DefaultStorageLimit, nil //nolint:nilerr // a stored value that does not parse falls back to the default
	}
	return n, nil
}

func attachmentEvent(c access.Caller, action string, org uuid.UUID, site *uuid.UUID, id uuid.UUID, details map[string]any) audit.Event {
	e := audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: org,
		TargetType: "doc_attachment", TargetID: id.String(), Details: details}
	if site != nil {
		e.SiteID = *site
	}
	return e
}

const attachmentColumns = `a.id, a.organization_id, a.site_id, a.asset_id, a.page_id, a.device_id, a.name, a.content_type, a.size_bytes, a.thumbnail IS NOT NULL,
	a.replaces_id, EXISTS (SELECT 1 FROM doc_attachments n WHERE n.replaces_id = a.id AND n.deleted_at IS NULL),
	coalesce(u.email, ''), a.uploaded_at, a.deleted_at, a.chunk_count, a.sha256`

const attachmentFrom = ` FROM doc_attachments a LEFT JOIN users u ON u.id = a.uploaded_by`

func scanAttachment(row pgx.Row) (Attachment, error) {
	var x Attachment
	err := row.Scan(&x.ID, &x.OrganizationID, &x.SiteID, &x.AssetID, &x.PageID, &x.DeviceID, &x.Name, &x.ContentType, &x.Size, &x.HasThumbnail,
		&x.ReplacesID, &x.Superseded, &x.UploadedBy, &x.UploadedAt, &x.DeletedAt, &x.chunks, &x.sha)
	switch {
	case x.PageID != nil:
		x.Subject = SubjectPage
	case x.DeviceID != nil:
		x.Subject = SubjectDevice
	case x.AssetID != nil:
		x.Subject = SubjectAsset
	case x.SiteID != nil:
		x.Subject = SubjectSite
	default:
		x.Subject = SubjectOrganization
	}
	x.Previewable = Previewable(x.ContentType)
	return x, err
}

// GetAttachment returns one attachment's metadata, trashed ones included.
func (s *Service) GetAttachment(ctx context.Context, c access.Caller, id uuid.UUID) (*Attachment, error) {
	var x Attachment
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		x, err = scanAttachment(tx.QueryRow(ctx, `SELECT `+attachmentColumns+attachmentFrom+` WHERE a.id = $1`, id))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	where := level(x.OrganizationID, x.SiteID)
	if err := c.Require(rbac.PermDocView, where); err != nil {
		return nil, err
	}
	x.CanManage = c.Can(rbac.PermDocManage, where)
	return &x, nil
}

// ListAttachments lists a subject's files, newest first; deleted ones only
// when asked for (the trash).
func (s *Service) ListAttachments(ctx context.Context, c access.Caller, kind string, id uuid.UUID, trash bool) ([]Attachment, error) {
	var org uuid.UUID
	var site *uuid.UUID
	var out []Attachment
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var where string
		switch kind {
		case SubjectOrganization:
			org = id
			if err := tx.QueryRow(ctx, `SELECT id FROM organizations WHERE id = $1`, id).Scan(&org); err != nil {
				return err
			}
			where = `a.organization_id = $1 AND a.site_id IS NULL AND a.page_id IS NULL`
		case SubjectSite:
			site = &id
			if err := tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, id).Scan(&org); err != nil {
				return err
			}
			where = `a.site_id = $1 AND a.asset_id IS NULL AND a.page_id IS NULL AND a.device_id IS NULL`
		case SubjectPage:
			if err := tx.QueryRow(ctx, `SELECT organization_id, site_id FROM doc_pages WHERE id = $1`, id).Scan(&org, &site); err != nil {
				return err
			}
			where = `a.page_id = $1`
		case SubjectDevice:
			if err := tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, id).Scan(&org, &site); err != nil {
				return err
			}
			where = `a.device_id = $1`
		default:
			var st uuid.UUID
			if err := tx.QueryRow(ctx, `SELECT organization_id, site_id FROM assets WHERE id = $1`, id).Scan(&org, &st); err != nil {
				return err
			}
			site = &st
			where = `a.asset_id = $1`
		}
		if trash {
			where += ` AND a.deleted_at IS NOT NULL`
		} else {
			where += ` AND a.deleted_at IS NULL`
		}
		rows, err := tx.Query(ctx, `SELECT `+attachmentColumns+attachmentFrom+` WHERE `+where+` ORDER BY a.uploaded_at DESC, a.id LIMIT 1000`, id)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			x, err := scanAttachment(rows)
			if err != nil {
				return err
			}
			out = append(out, x)
		}
		return rows.Err()
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	where := level(org, site)
	if err := c.Require(rbac.PermDocView, where); err != nil {
		return nil, err
	}
	can := c.Can(rbac.PermDocManage, where)
	for i := range out {
		out[i].CanManage = can
	}
	return out, nil
}

// Thumbnail returns an attachment's thumbnail (a PNG) in one query that
// reads no content, or NotFound when it has none.
func (s *Service) Thumbnail(ctx context.Context, c access.Caller, id uuid.UUID) ([]byte, error) {
	var org uuid.UUID
	var site *uuid.UUID
	var thumb []byte
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id, thumbnail FROM doc_attachments WHERE id = $1 AND deleted_at IS NULL`, id).Scan(&org, &site, &thumb)
	})
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && thumb == nil) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, level(org, site)); err != nil {
		return nil, err
	}
	return thumb, nil
}

// Stream is an attachment ready to be sent. Close it when done.
type Stream struct {
	Attachment
	svc     *Service
	scope   database.Scope
	release func()
}

// Close gives back the read slot.
func (st *Stream) Close() { st.release() }

// Open prepares a download, or with preview a picture shown as itself. The
// attachment is read under row-level security (a caller who cannot see it
// gets not found); a download's record, doc_attachment.download, is
// appended and committed before a byte is sent, and if it cannot be
// written, nothing is sent. Previews are not recorded: a page shows its
// pictures whenever it is read. At most four reads per person and 16 per
// process run at once; beyond them Open answers 429.
func (s *Service) Open(ctx context.Context, c access.Caller, id uuid.UUID, preview bool) (*Stream, error) {
	release, ok := s.attach.reads.take(c.Actor.ID)
	if !ok {
		return nil, busy("downloads")
	}
	keep := false
	defer func() {
		if !keep {
			release()
		}
	}()
	a, err := s.GetAttachment(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if a.DeletedAt != nil || (preview && !a.Previewable) {
		return nil, apperr.NotFound()
	}
	if !preview {
		err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
			return s.audit.Write(ctx, tx, attachmentEvent(c, "doc_attachment.download", a.OrganizationID, a.SiteID, a.ID,
				map[string]any{"contentType": a.ContentType, "size": a.Size}))
		})
		if err != nil {
			return nil, err
		}
	}
	keep = true
	return &Stream{Attachment: *a, svc: s, scope: c.Scope, release: release}, nil
}

// ErrCorrupt is returned by Copy when a chunk is missing or the content
// does not match its hash. Nothing of the last chunk has been written, so
// that a client that knows the length sees a failed download.
var ErrCorrupt = errors.New("docs: attachment is missing a chunk or does not match its hash")

// Copy writes the content to w one chunk at a time. Each chunk is read by
// its own query in its own short transaction with the caller's scope and
// written before the next is read, so a slow client holds no connection,
// lock or transaction. The hash is checked as the content streams, and the
// last chunk is written only once it matches.
func (st *Stream) Copy(ctx context.Context, w io.Writer) error {
	h := sha256.New()
	for seq := range st.chunks {
		var data []byte
		err := st.svc.db.ReadTx(ctx, st.scope, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT data FROM doc_attachment_chunks WHERE attachment_id = $1 AND seq = $2`, st.ID, seq).Scan(&data)
		})
		if errors.Is(err, pgx.ErrNoRows) {
			st.svc.attach.log.Error("attachment chunk missing", "attachment", st.ID.String(), "chunk", seq)
			return ErrCorrupt
		}
		if err != nil {
			return err
		}
		h.Write(data)
		if seq == st.chunks-1 && subtle.ConstantTimeCompare(h.Sum(nil), st.sha) != 1 {
			st.svc.attach.log.Error("attachment does not match its hash", "attachment", st.ID.String())
			return ErrCorrupt
		}
		if _, err := w.Write(data); err != nil {
			return err
		}
	}
	return nil
}

// DeleteAttachment moves an attachment to the trash for 30 days.
func (s *Service) DeleteAttachment(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.setTrashed(ctx, c, id, true)
}

// RestoreAttachment takes an attachment out of the trash.
func (s *Service) RestoreAttachment(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.setTrashed(ctx, c, id, false)
}

func (s *Service) setTrashed(ctx context.Context, c access.Caller, id uuid.UUID, trash bool) error {
	a, err := s.GetAttachment(ctx, c, id)
	if err != nil {
		return err
	}
	if err := c.Require(rbac.PermDocManage, level(a.OrganizationID, a.SiteID)); err != nil {
		return err
	}
	if (a.DeletedAt != nil) == trash {
		return apperr.Conflict("wrong_state", map[bool]string{true: "This file is already in the trash.", false: "This file is not in the trash."}[trash])
	}
	action := "doc_attachment.restore"
	query := `UPDATE doc_attachments SET deleted_at = NULL, deleted_by = NULL WHERE id = $1`
	if trash {
		action = "doc_attachment.delete"
		query = `UPDATE doc_attachments SET deleted_at = now(), deleted_by = $2 WHERE id = $1`
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		if trash {
			_, err = tx.Exec(ctx, query, id, nullID(c.Actor.ID))
		} else {
			_, err = tx.Exec(ctx, query, id)
		}
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, attachmentEvent(c, action, a.OrganizationID, a.SiteID, id,
			map[string]any{"contentType": a.ContentType, "size": a.Size}))
	})
}

// PurgeAttachments removes attachments that have been in the trash more
// than 30 days, with their chunks; the usage drops with them. It is run by
// the server's daily maintenance.
func (s *Service) PurgeAttachments(ctx context.Context) error {
	for {
		type gone struct {
			org  uuid.UUID
			site *uuid.UUID
		}
		var removed []gone
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			rows, err := tx.Query(ctx, `DELETE FROM doc_attachments WHERE id IN (
				SELECT id FROM doc_attachments WHERE deleted_at < now() - make_interval(days => $1) LIMIT 100)
				RETURNING organization_id, site_id`, TrashDays)
			if err != nil {
				return err
			}
			for rows.Next() {
				var g gone
				if err := rows.Scan(&g.org, &g.site); err != nil {
					rows.Close()
					return err
				}
				removed = append(removed, g)
			}
			rows.Close()
			if err := rows.Err(); err != nil {
				return err
			}
			counts := map[uuid.UUID]int{}
			for _, g := range removed {
				counts[g.org]++
			}
			sys := access.System("documentation")
			for org, n := range counts {
				e := attachmentEvent(sys, "doc_attachment.purge", org, nil, uuid.Nil, map[string]any{"count": n})
				e.TargetID = org.String()
				e.TargetType = "organization"
				if err := s.audit.Write(ctx, tx, e); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			return fmt.Errorf("purging the documentation trash: %w", err)
		}
		if len(removed) < 100 {
			return nil
		}
	}
}

// Usage is what an organization's documentation has used.
type Usage struct {
	UsedBytes  int64 `json:"usedBytes"`
	QuotaBytes int64 `json:"quotaBytes"`
	// Deployment is set for those who may change the limit
	// (settings.manage).
	Deployment *DeploymentUsage `json:"deployment,omitempty"`
}

// DeploymentUsage is the sum of every organization's usage against the
// deployment's limit.
type DeploymentUsage struct {
	UsedBytes  int64 `json:"usedBytes"`
	LimitBytes int64 `json:"limitBytes"`
}

// GetUsage reports an organization's usage and quota (doc.view), and the
// deployment's to those who hold settings.manage.
func (s *Service) GetUsage(ctx context.Context, c access.Caller, org uuid.UUID) (*Usage, error) {
	u := &Usage{QuotaBytes: DefaultQuotaBytes}
	var dep DeploymentUsage
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var one int
		if err := tx.QueryRow(ctx, `SELECT 1 FROM organizations WHERE id = $1`, org).Scan(&one); err != nil {
			return err
		}
		err := tx.QueryRow(ctx, `SELECT used_bytes, quota_bytes FROM doc_storage_usage WHERE organization_id = $1`, org).Scan(&u.UsedBytes, &u.QuotaBytes)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if err := tx.QueryRow(ctx, `SELECT used_bytes FROM doc_storage_total`).Scan(&dep.UsedBytes); err != nil {
			return err
		}
		dep.LimitBytes, err = storageLimit(ctx, tx)
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, rbac.Org(org)); err != nil {
		return nil, err
	}
	if c.CanGlobal(rbac.PermSettingsManage) {
		u.Deployment = &dep
	}
	return u, nil
}

// SetQuota changes an organization's quota (settings.manage).
func (s *Service) SetQuota(ctx context.Context, c access.Caller, org uuid.UUID, n int64) error {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return err
	}
	if n < 0 || n > 1<<50 {
		return apperr.Invalid("quotaBytes", "Give a size of zero or more.")
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var one int
		if err := tx.QueryRow(ctx, `SELECT 1 FROM organizations WHERE id = $1`, org).Scan(&one); errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		} else if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO doc_storage_usage (organization_id) VALUES ($1) ON CONFLICT DO NOTHING`, org); err != nil {
			return err
		}
		var old int64
		if err := tx.QueryRow(ctx, `SELECT quota_bytes FROM doc_storage_usage WHERE organization_id = $1 FOR UPDATE`, org).Scan(&old); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE doc_storage_usage SET quota_bytes = $2 WHERE organization_id = $1`, org, n); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "organization.documentation_quota_update", Outcome: audit.Success,
			OrganizationID: org, TargetType: "organization", TargetID: org.String(), Details: map[string]any{"from": old, "to": n}})
	})
}

// SetStorageLimit changes the deployment's limit (settings.manage).
func (s *Service) SetStorageLimit(ctx context.Context, c access.Caller, n int64) error {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return err
	}
	if n < 0 || n > 1<<50 {
		return apperr.Invalid("limitBytes", "Give a size of zero or more.")
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		old, err := storageLimit(ctx, tx)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO settings (key, value, updated_by) VALUES ($1, to_jsonb($2::bigint), (SELECT id FROM users WHERE id = $3))
			ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now(), updated_by = EXCLUDED.updated_by`,
			StorageLimitSetting, n, nullID(c.Actor.ID)); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "settings.documentation_limit_update", Outcome: audit.Success,
			TargetType: "settings", TargetID: StorageLimitSetting, Details: map[string]any{"from": old, "to": n}})
	})
}
