package docs

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"

	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Documentation pages (ADR-0066, "Pages"): Markdown or plain text at an
// organization, a site or a device. The server stores the source and never
// renders it. Every save is a revision; a person's saves within ten minutes
// are one revision; a save names the version it was made from.

// Limits of a page, matching the database's.
const (
	MaxPageBody      = 256 << 10
	MaxPageTitle     = 200
	MaxPageSection   = 100
	MaxRevisionNote  = 500
	MaxRedactReason  = 200
	CoalesceMinutes  = 10
	SavesPerMinute   = 60
	MaxTermsPerPage  = 10000
	TrashPages       = 30
	maxBulkRedactIDs = 200
)

// Page formats.
const (
	FormatMarkdown = "markdown"
	FormatText     = "text"
)

// Where a page can live (ParsePageSubject).
const (
	PageSubjectOrganization = "organization"
	PageSubjectSite         = "site"
	PageSubjectDevice       = "device"
)

// Page is a page. Body is set when one page is read, not in lists.
type Page struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"organizationId"`
	SiteID         *uuid.UUID `json:"siteId"`
	DeviceID       *uuid.UUID `json:"deviceId"`
	Title          string     `json:"title"`
	Format         string     `json:"format"`
	Body           *string    `json:"body,omitempty"`
	Section        string     `json:"section"`
	Pinned         bool       `json:"pinned"`
	Restricted     bool       `json:"restricted"`
	Revision       int        `json:"revision"`
	Version        int        `json:"version"`
	CreatedBy      string     `json:"createdBy"`
	UpdatedBy      string     `json:"updatedBy"`
	CreatedAt      time.Time  `json:"createdAt"`
	UpdatedAt      time.Time  `json:"updatedAt"`
	DeletedAt      *time.Time `json:"deletedAt,omitempty"`
	CanManage      bool       `json:"canManage"`
	// CanRestrict says the caller may restrict or unrestrict the page.
	CanRestrict bool `json:"canRestrict"`
}

// PageInput is a new page.
type PageInput struct {
	Title   string `json:"title"`
	Format  string `json:"format"`
	Body    string `json:"body"`
	Section string `json:"section"`
	Pinned  bool   `json:"pinned"`
	Note    string `json:"note"`
	// Restricted makes the page readable only with doc.view_restricted.
	Restricted bool `json:"restricted"`
	// AcknowledgeSecrets says the person saw the lines that look like
	// secrets and saves anyway.
	AcknowledgeSecrets bool `json:"acknowledgeSecrets"`
}

// PagePatch changes what it names. A change to the title, the format or
// the body is a save, which names the version it was made from.
type PagePatch struct {
	Title              *string `json:"title"`
	Format             *string `json:"format"`
	Body               *string `json:"body"`
	Section            *string `json:"section"`
	Pinned             *bool   `json:"pinned"`
	Restricted         *bool   `json:"restricted"`
	Note               string  `json:"note"`
	BaseVersion        *int    `json:"baseVersion"`
	AcknowledgeSecrets bool    `json:"acknowledgeSecrets"`
}

// Revision is one saved state of a page. Body and SHA256 are set when one
// revision is read.
type Revision struct {
	ID          uuid.UUID  `json:"id"`
	PageID      uuid.UUID  `json:"pageId"`
	Number      int        `json:"number"`
	Title       string     `json:"title"`
	Format      string     `json:"format"`
	Body        *string    `json:"body,omitempty"`
	SHA256      string     `json:"sha256,omitempty"`
	Size        int        `json:"size"`
	AuthorName  string     `json:"authorName"`
	Note        string     `json:"note"`
	CreatedAt   time.Time  `json:"createdAt"`
	LastSavedAt time.Time  `json:"lastSavedAt"`
	Redacted    bool       `json:"redacted"`
	RedactedAt  *time.Time `json:"redactedAt,omitempty"`
	// Current says it is the page's current revision (which cannot be redacted).
	Current bool `json:"current"`
}

// pageLimiter keeps saves to 60 a minute per person.
type pageLimiter struct {
	mu    sync.Mutex
	saves map[uuid.UUID][]time.Time
	now   func() time.Time
}

func (l *pageLimiter) allow(person uuid.UUID) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.saves == nil {
		l.saves = map[uuid.UUID][]time.Time{}
	}
	now := time.Now()
	if l.now != nil {
		now = l.now()
	}
	keep := l.saves[person][:0]
	for _, t := range l.saves[person] {
		if now.Sub(t) < time.Minute {
			keep = append(keep, t)
		}
	}
	if len(keep) >= SavesPerMinute {
		l.saves[person] = keep
		return false
	}
	l.saves[person] = append(keep, now)
	if len(l.saves) > 5000 {
		for p, ts := range l.saves {
			if len(ts) == 0 || now.Sub(ts[len(ts)-1]) >= time.Minute {
				delete(l.saves, p)
			}
		}
	}
	return true
}

// ParsePageSubject reads "organization:{id}", "site:{id}" or "device:{id}".
func ParsePageSubject(s string) (kind string, id uuid.UUID, err error) {
	k, v, ok := strings.Cut(s, ":")
	if !ok || (k != PageSubjectOrganization && k != PageSubjectSite && k != PageSubjectDevice) {
		return "", uuid.Nil, apperr.Invalid("subject", "Use organization:ID, site:ID or device:ID.")
	}
	id, err = uuid.Parse(v)
	if err != nil {
		return "", uuid.Nil, apperr.Invalid("subject", "The ID is not valid.")
	}
	return k, id, nil
}

// pageWhere is where a page lives: the organization, a site, or a device.
type pageWhere struct {
	org    uuid.UUID
	site   *uuid.UUID
	device *uuid.UUID
}

// resolvePageWhere finds the organization and site of an organization, a
// site or a device the caller can see. One it cannot see is not found.
func (s *Service) resolvePageWhere(ctx context.Context, c access.Caller, kind string, id uuid.UUID) (pageWhere, error) {
	var w pageWhere
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		switch kind {
		case PageSubjectOrganization:
			w.org = id
			return tx.QueryRow(ctx, `SELECT id FROM organizations WHERE id = $1`, id).Scan(&w.org)
		case PageSubjectSite:
			w.site = &id
			return tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, id).Scan(&w.org)
		default:
			w.device = &id
			return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, id).Scan(&w.org, &w.site)
		}
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return w, apperr.NotFound()
	}
	return w, err
}

// checkPage cleans and validates a page's text fields.
func checkPage(title, format, body, section, note *string) error {
	f := apperr.Fields{}
	if title != nil {
		*title = CleanLine(*title)
		f.Check(*title != "", "title", "Enter a title.")
		f.Check(!tooLong(*title, MaxPageTitle), "title", "Use at most 200 characters.")
	}
	if format != nil {
		f.Check(*format == FormatMarkdown || *format == FormatText, "format", "Choose Markdown or plain text.")
	}
	if body != nil {
		*body = CleanText(*body)
		f.Check(len(*body) <= MaxPageBody, "body", "A page holds at most 256 KiB of text.")
	}
	if section != nil {
		*section = CleanLine(*section)
		f.Check(!tooLong(*section, MaxPageSection), "section", "Use at most 100 characters.")
	}
	if note != nil {
		*note = CleanLine(*note)
		f.Check(!tooLong(*note, MaxRevisionNote), "note", "Use at most 500 characters.")
	}
	return f.Err()
}

const pageColumns = `p.id, p.organization_id, p.site_id, p.device_id, p.title, p.format, p.section, p.pinned, p.restricted, p.revision, p.version,
	p.created_by, p.updated_by, p.created_at, p.updated_at, p.deleted_at`

func scanPage(row pgx.Row, withBody bool) (Page, error) {
	var p Page
	dest := []any{&p.ID, &p.OrganizationID, &p.SiteID, &p.DeviceID, &p.Title, &p.Format, &p.Section, &p.Pinned, &p.Restricted, &p.Revision, &p.Version,
		&p.CreatedBy, &p.UpdatedBy, &p.CreatedAt, &p.UpdatedAt, &p.DeletedAt}
	if withBody {
		p.Body = new(string)
		dest = append(dest, p.Body)
	}
	err := row.Scan(dest...)
	return p, err
}

func (s *Service) pageCaps(c access.Caller, p *Page) {
	where := level(p.OrganizationID, p.SiteID)
	p.CanManage = c.Can(rbac.PermDocManage, where)
	p.CanRestrict = p.CanManage && c.Can(rbac.PermDocViewRestricted, where)
}

// GetPage reads one page with its text, trashed ones included. A page the
// caller cannot read is not found. Reading a restricted page is audited.
func (s *Service) GetPage(ctx context.Context, c access.Caller, id uuid.UUID) (*Page, error) {
	var p Page
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		p, err = scanPage(tx.QueryRow(ctx, `SELECT `+pageColumns+`, p.body FROM doc_pages p WHERE p.id = $1`, id), true)
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, level(p.OrganizationID, p.SiteID)); err != nil {
		return nil, err
	}
	if p.Restricted {
		if err := c.Require(rbac.PermDocViewRestricted, level(p.OrganizationID, p.SiteID)); err != nil {
			return nil, apperr.NotFound()
		}
	}
	s.pageCaps(c, &p)
	return &p, nil
}

// ReadPage is GetPage for a person opening the page: a restricted page's
// read is recorded (doc_page.view_restricted), since these are the pages
// someone chose to protect.
func (s *Service) ReadPage(ctx context.Context, c access.Caller, id uuid.UUID) (*Page, error) {
	p, err := s.GetPage(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if p.Restricted {
		err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
			return s.audit.Write(ctx, tx, pageEvent(c, "doc_page.view_restricted", p, nil))
		})
		if err != nil {
			return nil, err
		}
	}
	return p, nil
}

func pageEvent(c access.Caller, action string, p *Page, details map[string]any) audit.Event {
	e := audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: p.OrganizationID,
		TargetType: "doc_page", TargetID: p.ID.String(), Details: details}
	if p.SiteID != nil {
		e.SiteID = *p.SiteID
	}
	return e
}

// ListPages lists the pages at a level (not their text): pinned first, then
// by section and title. The trash lists the deleted ones.
func (s *Service) ListPages(ctx context.Context, c access.Caller, kind string, id uuid.UUID, trash bool) ([]Page, error) {
	w, err := s.resolvePageWhere(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, level(w.org, w.site)); err != nil {
		return nil, err
	}
	cond := `p.organization_id = $1 AND p.site_id IS NULL AND p.device_id IS NULL`
	arg := w.org
	switch kind {
	case PageSubjectSite:
		cond, arg = `p.site_id = $1 AND p.device_id IS NULL`, id
	case PageSubjectDevice:
		cond, arg = `p.device_id = $1`, id
	}
	if trash {
		cond += ` AND p.deleted_at IS NOT NULL`
	} else {
		cond += ` AND p.deleted_at IS NULL`
	}
	var out []Page
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+pageColumns+` FROM doc_pages p WHERE `+cond+
			` ORDER BY p.pinned DESC, lower(p.section), lower(p.title), p.id LIMIT 2000`, arg)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			p, err := scanPage(rows, false)
			if err != nil {
				return err
			}
			out = append(out, p)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	for i := range out {
		s.pageCaps(c, &out[i])
	}
	return out, nil
}

// searchText is the text a page's terms are taken from: the title and the
// body with every line that looks like a secret left out.
func searchText(title, body string) string {
	return title + "\n" + withoutSecretLines(body)
}

// writeTerms replaces a page's search terms.
func writeTerms(ctx context.Context, tx pgx.Tx, p *Page, title, body string) error {
	if _, err := tx.Exec(ctx, `DELETE FROM doc_search_terms WHERE page_id = $1`, p.ID); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `INSERT INTO doc_search_terms (organization_id, site_id, restricted, term, page_id)
		SELECT $1, $2, $3, t, $4 FROM (SELECT DISTINCT unnest(tsvector_to_array(to_tsvector('simple', $5))) AS t) x
		WHERE octet_length(t) <= 64 LIMIT $6`, p.OrganizationID, p.SiteID, p.Restricted, p.ID, searchText(title, body), MaxTermsPerPage)
	return err
}

func (s *Service) allowSave(c access.Caller) error {
	if !s.pageSaves.allow(c.Actor.ID) {
		return apperr.TooMany("saving_too_fast", "Too many saves in a minute. Wait a moment and save again.", 10*time.Second)
	}
	return nil
}

func secretConflict(lines []int) error {
	return apperr.ConflictLines("secret_like_text",
		"Some lines look like a password, a key or a token. Store secrets in a password manager or in a credential, not in a page.", lines)
}

// CreatePage adds a page at an organization, a site or a device.
func (s *Service) CreatePage(ctx context.Context, c access.Caller, kind string, id uuid.UUID, in PageInput) (*Page, error) {
	w, err := s.resolvePageWhere(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	where := level(w.org, w.site)
	if err := c.Require(rbac.PermDocManage, where); err != nil {
		return nil, err
	}
	if in.Format == "" {
		in.Format = FormatMarkdown
	}
	if err := checkPage(&in.Title, &in.Format, &in.Body, &in.Section, &in.Note); err != nil {
		return nil, err
	}
	if in.Restricted {
		if err := c.Require(rbac.PermDocViewRestricted, where); err != nil {
			return nil, err
		}
	}
	if lines := SecretLines("", in.Body); len(lines) > 0 && !in.AcknowledgeSecrets {
		return nil, secretConflict(lines)
	}
	if err := s.allowSave(c); err != nil {
		return nil, err
	}
	var pid uuid.UUID
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := s.checkPageQuota(ctx, tx, w.org, int64(len(in.Body))); err != nil {
			return err
		}
		p := Page{OrganizationID: w.org, SiteID: w.site, DeviceID: w.device, Restricted: in.Restricted}
		if err := tx.QueryRow(ctx, `INSERT INTO doc_pages (organization_id, site_id, device_id, title, format, body, section, pinned, restricted, created_by, updated_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $10) RETURNING id`,
			w.org, w.site, w.device, in.Title, in.Format, in.Body, in.Section, in.Pinned, in.Restricted, c.Actor.Label).Scan(&pid); err != nil {
			return err
		}
		p.ID = pid
		if err := insertRevision(ctx, tx, c, &p, 1, in.Title, in.Format, in.Body, in.Note); err != nil {
			return err
		}
		if err := writeTerms(ctx, tx, &p, in.Title, in.Body); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, pageEvent(c, "doc_page.create", &p, pageDetails(in.Format, len(in.Body), in.Restricted, false, 0, len(SecretLines("", in.Body)))))
	})
	if err != nil {
		return nil, err
	}
	s.noticeAfterWrite(ctx, w.org)
	return s.GetPage(ctx, c, pid)
}

// pageDetails are an audit record's details: sizes and counts, never a
// title or text.
func pageDetails(format string, size int, restricted, coalesced bool, revision, acknowledged int) map[string]any {
	d := map[string]any{"format": format, "size": size}
	if restricted {
		d["restricted"] = true
	}
	if coalesced {
		d["coalesced"] = true
	}
	if revision > 0 {
		d["revision"] = revision
	}
	if acknowledged > 0 {
		d["secretWarningAcknowledged"] = acknowledged
	}
	return d
}

func insertRevision(ctx context.Context, tx pgx.Tx, c access.Caller, p *Page, number int, title, format, body, note string) error {
	sum := sha256.Sum256([]byte(body))
	_, err := tx.Exec(ctx, `INSERT INTO doc_page_revisions (page_id, organization_id, number, title, format, body, size_bytes, sha256, author_id, author_name, note)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)`,
		p.ID, p.OrganizationID, number, title, format, body, len(body), sum[:], nullID(c.Actor.ID), c.Actor.Label, note)
	return err
}

// errPageChanged is the refusal of a save made from a version the page has
// moved on from.
func errPageChanged(by string, at time.Time) error {
	return apperr.Conflict("page_changed",
		fmt.Sprintf("%s saved this page at %s, after you opened it. Reload it to see their version, and merge yours into it.",
			cmpName(by), at.UTC().Format("2006-01-02 15:04 UTC")))
}

func cmpName(s string) string {
	if s == "" {
		return "Someone"
	}
	return s
}

// UpdatePage changes a page. A change to its title, format or body is a save
// and names the version it was made from (baseVersion): if the page has
// moved on the save is refused and nothing is merged. A person's saves
// within ten minutes of their own revision replace it. Section, pinned and
// restricted change the page without a revision.
func (s *Service) UpdatePage(ctx context.Context, c access.Caller, id uuid.UUID, in PagePatch) (*Page, error) {
	cur, err := s.GetPage(ctx, c, id)
	if err != nil {
		return nil, err
	}
	where := level(cur.OrganizationID, cur.SiteID)
	if err := c.Require(rbac.PermDocManage, where); err != nil {
		return nil, err
	}
	if cur.DeletedAt != nil {
		return nil, apperr.Conflict("page_deleted", "This page is in the trash. Restore it to change it.")
	}
	if err := checkPage(in.Title, in.Format, in.Body, in.Section, &in.Note); err != nil {
		return nil, err
	}
	saving := in.Title != nil || in.Format != nil || in.Body != nil
	if saving && in.BaseVersion == nil {
		return nil, apperr.Invalid("baseVersion", "Say which version of the page this change was made from.")
	}
	if in.Restricted != nil && *in.Restricted != cur.Restricted {
		if err := c.Require(rbac.PermDocViewRestricted, where); err != nil {
			return nil, err
		}
	}
	if saving {
		if err := s.allowSave(c); err != nil {
			return nil, err
		}
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		locked, err := scanPage(tx.QueryRow(ctx, `SELECT `+pageColumns+`, p.body FROM doc_pages p WHERE p.id = $1 FOR UPDATE`, id), true)
		if err != nil {
			return err
		}
		next, coalesced, lines, err := s.applyPatch(ctx, tx, c, &locked, in, saving)
		if err != nil {
			return err
		}
		details := pageDetails(next.Format, len(*next.Body), next.Restricted, coalesced, next.Revision, lines)
		if in.Restricted != nil && *in.Restricted != locked.Restricted {
			action := "doc_page.restrict"
			if !*in.Restricted {
				action = "doc_page.unrestrict"
			}
			if err := s.audit.Write(ctx, tx, pageEvent(c, action, next, nil)); err != nil {
				return err
			}
		}
		if saving || in.Section != nil || in.Pinned != nil {
			return s.audit.Write(ctx, tx, pageEvent(c, "doc_page.update", next, details))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	if saving {
		s.noticeAfterWrite(ctx, cur.OrganizationID)
	}
	return s.GetPage(ctx, c, id)
}

// applyPatch writes a patch to the locked page, in the caller's
// transaction, and returns the page as it is now, whether the save replaced
// the person's last revision, and how many secret-like lines it
// acknowledged.
func (s *Service) applyPatch(ctx context.Context, tx pgx.Tx, c access.Caller, cur *Page, in PagePatch, saving bool) (*Page, bool, int, error) {
	next := *cur
	if cur.DeletedAt != nil {
		return nil, false, 0, apperr.Conflict("page_deleted", "This page is in the trash. Restore it to change it.")
	}
	if saving && *in.BaseVersion != cur.Version {
		var by string
		var at time.Time
		_ = tx.QueryRow(ctx, `SELECT author_name, last_saved_at FROM doc_page_revisions WHERE page_id = $1 AND number = $2`, cur.ID, cur.Revision).Scan(&by, &at)
		return nil, false, 0, errPageChanged(by, at)
	}
	if in.Title != nil {
		next.Title = *in.Title
	}
	if in.Format != nil {
		next.Format = *in.Format
	}
	newBody := *cur.Body
	if in.Body != nil {
		newBody = *in.Body
	}
	next.Body = &newBody
	if in.Section != nil {
		next.Section = *in.Section
	}
	if in.Pinned != nil {
		next.Pinned = *in.Pinned
	}
	if in.Restricted != nil {
		next.Restricted = *in.Restricted
	}
	lines := 0
	coalesced := false
	if saving {
		ls := SecretLines(*cur.Body, newBody)
		if len(ls) > 0 && !in.AcknowledgeSecrets {
			return nil, false, 0, secretConflict(ls)
		}
		lines = len(ls)
		sum := sha256.Sum256([]byte(newBody))
		var rid *uuid.UUID
		if err := tx.QueryRow(ctx, `SELECT easyrmm_doc_revision_coalesce($1, $2, $3, $4, $5, $6, $7)`,
			cur.ID, nullID(c.Actor.ID), next.Title, next.Format, newBody, sum[:], in.Note).Scan(&rid); err != nil {
			return nil, false, 0, err
		}
		coalesced = rid != nil
		need := int64(len(newBody))
		if coalesced {
			need = max(0, need-int64(len(*cur.Body)))
		}
		if need > 0 {
			if err := s.checkPageQuota(ctx, tx, cur.OrganizationID, need); err != nil {
				return nil, false, 0, err
			}
		}
		if !coalesced {
			next.Revision = cur.Revision + 1
			if err := insertRevision(ctx, tx, c, &next, next.Revision, next.Title, next.Format, newBody, in.Note); err != nil {
				return nil, false, 0, err
			}
		}
		next.Version = cur.Version + 1
	}
	updatedBy := cur.UpdatedBy
	if saving {
		updatedBy = c.Actor.Label
	}
	if _, err := tx.Exec(ctx, `UPDATE doc_pages SET title = $2, format = $3, body = $4, section = $5, pinned = $6, restricted = $7,
		revision = $8, version = $9, updated_by = $10, updated_at = now() WHERE id = $1`,
		cur.ID, next.Title, next.Format, newBody, next.Section, next.Pinned, next.Restricted, next.Revision, next.Version,
		updatedBy); err != nil {
		return nil, false, 0, err
	}
	if saving || next.Restricted != cur.Restricted {
		if err := writeTerms(ctx, tx, &next, next.Title, newBody); err != nil {
			return nil, false, 0, err
		}
	}
	return &next, coalesced, lines, nil
}

// MovePage moves a page between its organization and one of its sites, with
// doc.manage at both. A device's page does not move; nothing moves between
// organizations.
func (s *Service) MovePage(ctx context.Context, c access.Caller, id uuid.UUID, site *uuid.UUID) (*Page, error) {
	cur, err := s.GetPage(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if cur.DeviceID != nil {
		return nil, apperr.Invalid("siteId", "A device's page stays with the device.")
	}
	if err := c.Require(rbac.PermDocManage, level(cur.OrganizationID, cur.SiteID)); err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, level(cur.OrganizationID, site)); err != nil {
		return nil, err
	}
	if cur.Restricted {
		if err := c.Require(rbac.PermDocViewRestricted, level(cur.OrganizationID, site)); err != nil {
			return nil, err
		}
	}
	if (cur.SiteID == nil) == (site == nil) && (site == nil || *site == *cur.SiteID) {
		return cur, nil
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if site != nil {
			var n int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM sites WHERE id = $1 AND organization_id = $2`, *site, cur.OrganizationID).Scan(&n); err != nil {
				return err
			}
			if n == 0 {
				return apperr.Invalid("siteId", "Choose a site of this organization.")
			}
		}
		if _, err := tx.Exec(ctx, `UPDATE doc_attachments SET site_id = $2 WHERE page_id = $1`, id, site); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE doc_pages SET site_id = $2, updated_at = now() WHERE id = $1`, id, site); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE doc_search_terms SET site_id = $2 WHERE page_id = $1`, id, site); err != nil {
			return err
		}
		d := map[string]any{}
		if cur.SiteID != nil {
			d["from"] = cur.SiteID.String()
		}
		if site != nil {
			d["to"] = site.String()
		}
		return s.audit.Write(ctx, tx, pageEvent(c, "doc_page.move", cur, d))
	})
	if err != nil {
		return nil, err
	}
	return s.GetPage(ctx, c, id)
}

// DeletePage moves a page to the trash for 30 days.
func (s *Service) DeletePage(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.setPageTrashed(ctx, c, id, true)
}

// RestorePage takes a page out of the trash.
func (s *Service) RestorePage(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.setPageTrashed(ctx, c, id, false)
}

func (s *Service) setPageTrashed(ctx context.Context, c access.Caller, id uuid.UUID, trash bool) error {
	p, err := s.GetPage(ctx, c, id)
	if err != nil {
		return err
	}
	if err := c.Require(rbac.PermDocManage, level(p.OrganizationID, p.SiteID)); err != nil {
		return err
	}
	if (p.DeletedAt != nil) == trash {
		return apperr.NotFound()
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		action := "doc_page.delete"
		if trash {
			_, err = tx.Exec(ctx, `UPDATE doc_pages SET deleted_at = now(), deleted_by = $2 WHERE id = $1`, id, c.Actor.Label)
		} else {
			action = "doc_page.restore"
			_, err = tx.Exec(ctx, `UPDATE doc_pages SET deleted_at = NULL, deleted_by = NULL WHERE id = $1`, id)
		}
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, pageEvent(c, action, p, nil))
	})
}

// EmptyPageTrash deletes an organization's trashed pages at once, to free
// its quota. Organization Administrators only.
func (s *Service) EmptyPageTrash(ctx context.Context, c access.Caller, org uuid.UUID) (int, error) {
	if _, err := s.resolvePageWhere(ctx, c, PageSubjectOrganization, org); err != nil {
		return 0, err
	}
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return 0, err
	}
	var n int
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `DELETE FROM doc_pages WHERE organization_id = $1 AND deleted_at IS NOT NULL`, org)
		if err != nil {
			return err
		}
		n = int(tag.RowsAffected())
		e := audit.Event{Actor: c.Actor, Action: "doc_page.empty_trash", Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"count": n}}
		return s.audit.Write(ctx, tx, e)
	})
	return n, err
}

// PurgePages deletes pages that have been in the trash longer than 30 days,
// with their revisions; it is run by the server's daily maintenance and
// records one entry per organization with the count.
func (s *Service) PurgePages(ctx context.Context) error {
	for {
		var removed []uuid.UUID
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			rows, err := tx.Query(ctx, `DELETE FROM doc_pages WHERE id IN (
				SELECT id FROM doc_pages WHERE deleted_at < now() - make_interval(days => $1) LIMIT 100) RETURNING organization_id`, TrashPages)
			if err != nil {
				return err
			}
			counts := map[uuid.UUID]int{}
			for rows.Next() {
				var org uuid.UUID
				if err := rows.Scan(&org); err != nil {
					rows.Close()
					return err
				}
				counts[org]++
				removed = append(removed, org)
			}
			rows.Close()
			if err := rows.Err(); err != nil {
				return err
			}
			sys := access.System("documentation")
			for org, n := range counts {
				e := audit.Event{Actor: sys.Actor, Action: "doc_page.purge", Outcome: audit.Success, OrganizationID: org,
					TargetType: "organization", TargetID: org.String(), Details: map[string]any{"count": n}}
				if err := s.audit.Write(ctx, tx, e); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			return fmt.Errorf("purging the page trash: %w", err)
		}
		if len(removed) < 100 {
			return nil
		}
	}
}

// ---------------------------------------------------------------------------
// Revisions
// ---------------------------------------------------------------------------

const revisionColumns = `v.id, v.page_id, v.number, v.title, v.format, v.size_bytes, v.author_name, v.note, v.created_at, v.last_saved_at,
	v.redacted_at, p.revision = v.number`

func scanRevision(row pgx.Row, withBody bool) (Revision, error) {
	var r Revision
	dest := []any{&r.ID, &r.PageID, &r.Number, &r.Title, &r.Format, &r.Size, &r.AuthorName, &r.Note, &r.CreatedAt, &r.LastSavedAt, &r.RedactedAt, &r.Current}
	var sum []byte
	if withBody {
		r.Body = new(string)
		dest = append(dest, r.Body, &sum)
	}
	err := row.Scan(dest...)
	r.Redacted = r.RedactedAt != nil
	if len(sum) == 32 {
		r.SHA256 = fmt.Sprintf("%x", sum)
	}
	return r, err
}

// ListRevisions lists a page's revisions, newest first, without their text.
func (s *Service) ListRevisions(ctx context.Context, c access.Caller, pageID uuid.UUID) ([]Revision, error) {
	if _, err := s.GetPage(ctx, c, pageID); err != nil {
		return nil, err
	}
	var out []Revision
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+revisionColumns+` FROM doc_page_revisions v JOIN doc_pages p ON p.id = v.page_id
			WHERE v.page_id = $1 ORDER BY v.number DESC LIMIT 1000`, pageID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			r, err := scanRevision(rows, false)
			if err != nil {
				return err
			}
			out = append(out, r)
		}
		return rows.Err()
	})
	return out, err
}

// GetRevision reads one revision with its text and its SHA-256, shown to
// whoever can read its text and nowhere else.
func (s *Service) GetRevision(ctx context.Context, c access.Caller, pageID uuid.UUID, number int) (*Revision, error) {
	if _, err := s.GetPage(ctx, c, pageID); err != nil {
		return nil, err
	}
	var r Revision
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		r, err = scanRevision(tx.QueryRow(ctx, `SELECT `+revisionColumns+`, v.body, v.sha256 FROM doc_page_revisions v JOIN doc_pages p ON p.id = v.page_id
			WHERE v.page_id = $1 AND v.number = $2`, pageID, number), true)
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return &r, err
}

// RestoreRevision saves a revision's text as a new revision; history is
// never rewritten.
func (s *Service) RestoreRevision(ctx context.Context, c access.Caller, pageID uuid.UUID, number int, baseVersion int) (*Page, error) {
	r, err := s.GetRevision(ctx, c, pageID, number)
	if err != nil {
		return nil, err
	}
	if r.Redacted {
		return nil, apperr.Conflict("revision_redacted", "This revision was redacted: its text is gone.")
	}
	title, format, body := r.Title, r.Format, *r.Body
	return s.UpdatePage(ctx, c, pageID, PagePatch{Title: &title, Format: &format, Body: &body, BaseVersion: &baseVersion,
		Note: fmt.Sprintf("Restored revision %d", number), AcknowledgeSecrets: true})
}

// RedactRevision empties a revision's title and text for a secret pasted
// into a page. The page's current revision cannot be redacted: save a
// corrected one first. Organization Administrators only, with a reason.
func (s *Service) RedactRevision(ctx context.Context, c access.Caller, pageID uuid.UUID, number int, reason string) error {
	p, err := s.GetPage(ctx, c, pageID)
	if err != nil {
		return err
	}
	if err := c.Require(rbac.PermOrgManage, rbac.Org(p.OrganizationID)); err != nil {
		return err
	}
	reason = CleanLine(reason)
	if reason == "" || tooLong(reason, MaxRedactReason) {
		return apperr.Invalid("reason", "Give a reason of at most 200 characters.")
	}
	if number == p.Revision {
		return apperr.Conflict("current_revision", "The current revision cannot be redacted. Save a corrected revision first.")
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var id uuid.UUID
		if err := tx.QueryRow(ctx, `SELECT id FROM doc_page_revisions WHERE page_id = $1 AND number = $2`, pageID, number).Scan(&id); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return apperr.NotFound()
			}
			return err
		}
		var ok bool
		if err := tx.QueryRow(ctx, `SELECT easyrmm_doc_revision_redact($1, $2)`, id, c.Actor.Label).Scan(&ok); err != nil {
			return err
		}
		if !ok {
			return apperr.Conflict("revision_redacted", "This revision is already redacted.")
		}
		return s.audit.Write(ctx, tx, pageEvent(c, "doc_page.redact_revision", p, map[string]any{"revision": number, "reason": reason}))
	})
}

// RedactHistory redacts every revision but the current one of the pages
// named (or of every page of the organization), in one transaction: for a
// request to erase what is kept about someone, after the current texts were
// edited. One audit record, with the counts and the pages' IDs.
func (s *Service) RedactHistory(ctx context.Context, c access.Caller, org uuid.UUID, pages []uuid.UUID, all bool, reason string) (int, error) {
	if _, err := s.resolvePageWhere(ctx, c, PageSubjectOrganization, org); err != nil {
		return 0, err
	}
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return 0, err
	}
	reason = CleanLine(reason)
	if reason == "" || tooLong(reason, MaxRedactReason) {
		return 0, apperr.Invalid("reason", "Give a reason of at most 200 characters.")
	}
	if all == (len(pages) > 0) {
		return 0, apperr.Invalid("pages", "Choose pages, or every page of the organization.")
	}
	var done int
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		q := `SELECT v.id, v.page_id FROM doc_page_revisions v JOIN doc_pages p ON p.id = v.page_id
			WHERE p.organization_id = $1 AND p.revision <> v.number AND v.redacted_at IS NULL`
		args := []any{org}
		if !all {
			q += ` AND v.page_id = ANY ($2)`
			args = append(args, pages)
		}
		rows, err := tx.Query(ctx, q, args...)
		if err != nil {
			return err
		}
		type rev struct{ id, page uuid.UUID }
		var revs []rev
		for rows.Next() {
			var r rev
			if err := rows.Scan(&r.id, &r.page); err != nil {
				rows.Close()
				return err
			}
			revs = append(revs, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		touched := map[uuid.UUID]bool{}
		for _, r := range revs {
			var ok bool
			if err := tx.QueryRow(ctx, `SELECT easyrmm_doc_revision_redact($1, $2)`, r.id, c.Actor.Label).Scan(&ok); err != nil {
				return err
			}
			if ok {
				done++
				touched[r.page] = true
			}
		}
		ids := make([]string, 0, len(touched))
		for id := range touched {
			ids = append(ids, id.String())
		}
		slices.Sort(ids)
		if len(ids) > maxBulkRedactIDs {
			ids = ids[:maxBulkRedactIDs]
		}
		e := audit.Event{Actor: c.Actor, Action: "doc_page.redact_history", Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(),
			Details: map[string]any{"revisions": done, "pages": len(touched), "pageIds": ids, "reason": reason, "all": all}}
		return s.audit.Write(ctx, tx, e)
	})
	return done, err
}
