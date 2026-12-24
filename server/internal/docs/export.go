package docs

import (
	"archive/zip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"path"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The documentation export (ADR-0066, "Pages"): for handing a customer's
// documentation over, a ZIP with each page's current text as a Markdown or
// text file in a folder per site, the files attached to the organization,
// its sites, its devices and its pages, and a JSON manifest. Revisions are left out, and
// credentials are not in it. Restricted pages are in it only for a caller
// who may read them, by the policies themselves. The export is recorded
// before it starts and no transaction is held while it is sent.

const (
	exportsPerProcess = 2
	exportFormat      = "easyrmm-documentation-export-v1"
	maxExportPages    = 20000
)

type exportState struct {
	mu   sync.Mutex
	orgs map[uuid.UUID]bool
	all  int
}

func (e *exportState) take(org uuid.UUID) (func(), bool) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.orgs == nil {
		e.orgs = map[uuid.UUID]bool{}
	}
	if e.orgs[org] || e.all >= exportsPerProcess {
		return nil, false
	}
	e.orgs[org], e.all = true, e.all+1
	return func() {
		e.mu.Lock()
		delete(e.orgs, org)
		e.all--
		e.mu.Unlock()
	}, true
}

// ExportPlan is what an export holds, counted before it starts.
type ExportPlan struct {
	Pages       int `json:"pages"`
	Attachments int `json:"attachments"`
	Contacts    int `json:"contacts"`
}

type exportManifest struct {
	Format       string           `json:"format"`
	ExportedAt   time.Time        `json:"exportedAt"`
	Organization map[string]any   `json:"organization"`
	Sites        []map[string]any `json:"sites"`
	Pages        []manifestPage   `json:"pages"`
	Contacts     []Contact        `json:"contacts"`
	Places       []Place          `json:"places"`
	VLANs        []VLAN           `json:"vlans"`
	Subnets      []Subnet         `json:"subnets"`
	Addresses    []Assignment     `json:"addresses"`
	Attachments  []manifestFile   `json:"attachments"`
	Credentials  string           `json:"credentials"`
}

type manifestPage struct {
	ID        uuid.UUID  `json:"id"`
	SiteID    *uuid.UUID `json:"siteId"`
	DeviceID  *uuid.UUID `json:"deviceId"`
	Title     string     `json:"title"`
	Format    string     `json:"format"`
	Section   string     `json:"section"`
	Pinned    bool       `json:"pinned"`
	Revisions int        `json:"revisions"`
	// Assets are the IDs of the assets the page links to, as the assets CSV
	// names them.
	Assets    []uuid.UUID `json:"assets"`
	File      string      `json:"file"`
	UpdatedAt time.Time   `json:"updatedAt"`
}

type manifestFile struct {
	ID          uuid.UUID  `json:"id"`
	Subject     string     `json:"subject"`
	SubjectID   *uuid.UUID `json:"subjectId,omitempty"`
	SiteID      *uuid.UUID `json:"siteId"`
	Name        string     `json:"name"`
	ContentType string     `json:"contentType"`
	Size        int64      `json:"size"`
	File        string     `json:"file"`
}

// exportName makes a name safe for a path in the archive: no separators or
// control characters, at most 80 characters.
func exportName(s string) string {
	s = strings.Map(func(r rune) rune {
		switch {
		case r < 0x20 || r == 0x7f || strings.ContainsRune(`/\:*?"<>|`, r):
			return '_'
		}
		return r
	}, s)
	s = strings.Trim(strings.TrimSpace(s), ".")
	if r := []rune(s); len(r) > 80 {
		s = string(r[:80])
	}
	if s == "" {
		s = "untitled"
	}
	return s
}

// Export writes the organization's documentation to w as a ZIP. The
// caller must hold org.manage there (Organization Administrators and Super
// Administrators). At most one export per organization and two per server
// run at once; beyond them it answers 429. The record is written first.
func (s *Service) Export(ctx context.Context, c access.Caller, org uuid.UUID, w io.Writer) (*ExportPlan, error) {
	if _, err := s.resolvePageWhere(ctx, c, PageSubjectOrganization, org); err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return nil, err
	}
	release, ok := s.exports.take(org)
	if !ok {
		return nil, busy("exports")
	}
	defer release()

	// What the export holds, read in short transactions.
	var plan ExportPlan
	var orgName string
	var sites []map[string]any
	var pages []Page
	var files []Attachment
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `SELECT name FROM organizations WHERE id = $1`, org).Scan(&orgName); err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT id, name FROM sites WHERE organization_id = $1 ORDER BY name, id`, org)
		if err != nil {
			return err
		}
		for rows.Next() {
			var id uuid.UUID
			var name string
			if err := rows.Scan(&id, &name); err != nil {
				rows.Close()
				return err
			}
			sites = append(sites, map[string]any{"id": id, "name": name})
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		prows, err := tx.Query(ctx, `SELECT `+pageColumns+` FROM doc_pages p WHERE p.organization_id = $1 AND p.deleted_at IS NULL
			ORDER BY p.created_at, p.id LIMIT $2`, org, maxExportPages)
		if err != nil {
			return err
		}
		for prows.Next() {
			p, err := scanPage(prows, false)
			if err != nil {
				prows.Close()
				return err
			}
			pages = append(pages, p)
		}
		prows.Close()
		if err := prows.Err(); err != nil {
			return err
		}
		arows, err := tx.Query(ctx, `SELECT `+attachmentColumns+attachmentFrom+` WHERE a.organization_id = $1 AND a.deleted_at IS NULL
			ORDER BY a.uploaded_at, a.id LIMIT 20000`, org)
		if err != nil {
			return err
		}
		defer arows.Close()
		for arows.Next() {
			a, err := scanAttachment(arows)
			if err != nil {
				return err
			}
			files = append(files, a)
		}
		return arows.Err()
	})
	if err != nil {
		return nil, err
	}
	m := exportManifest{Format: exportFormat, //nolint:gosec // a note about credentials, not one ExportedAt: time.Now().UTC(), Organization: map[string]any{"id": org, "name": orgName},
		Sites: sites, Credentials: "Stored credentials are not exported. Their names and where they are kept stay with the MSP."}
	contacts, _, err := s.ListContacts(ctx, c, org, ContactQuery{Limit: MaxContactsAtLevel})
	if err != nil {
		return nil, err
	}
	m.Contacts = contacts
	for _, st := range sites {
		id := st["id"].(uuid.UUID)
		if ps, err := s.ListPlaces(ctx, c, id); err == nil {
			m.Places = append(m.Places, ps...)
		}
	}
	if m.VLANs, err = s.ListVLANs(ctx, c, org, nil); err != nil {
		return nil, err
	}
	if m.Subnets, err = s.ListSubnets(ctx, c, org, nil); err != nil {
		return nil, err
	}
	if m.Addresses, err = s.ListAssignments(ctx, c, org, nil, nil); err != nil {
		return nil, err
	}
	plan = ExportPlan{Pages: len(pages), Attachments: len(files), Contacts: len(m.Contacts)}

	// The record first: if it cannot be written, nothing is sent.
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "doc.export", Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(),
			Details: map[string]any{"pages": plan.Pages, "attachments": plan.Attachments, "contacts": plan.Contacts}})
	})
	if err != nil {
		return nil, err
	}

	siteName := map[uuid.UUID]string{}
	for _, st := range sites {
		siteName[st["id"].(uuid.UUID)] = exportName(st["name"].(string))
	}
	zw := zip.NewWriter(w)
	used := map[string]bool{}
	unique := func(p string) string {
		base, ext := p, path.Ext(p)
		base = strings.TrimSuffix(base, ext)
		out := p
		for i := 2; used[strings.ToLower(out)]; i++ {
			out = fmt.Sprintf("%s (%d)%s", base, i, ext)
		}
		used[strings.ToLower(out)] = true
		return out
	}
	dir := func(site *uuid.UUID) string {
		if site == nil {
			return "organization"
		}
		return "sites/" + siteName[*site]
	}
	for _, p := range pages {
		var body string
		var revs int
		linked := []uuid.UUID{}
		err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
			if err := tx.QueryRow(ctx, `SELECT body FROM doc_pages WHERE id = $1`, p.ID).Scan(&body); err != nil {
				return err
			}
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM doc_page_revisions WHERE page_id = $1`, p.ID).Scan(&revs); err != nil {
				return err
			}
			rows, err := tx.Query(ctx, `SELECT asset_id FROM doc_page_links WHERE page_id = $1 ORDER BY asset_id`, p.ID)
			if err != nil {
				return err
			}
			defer rows.Close()
			for rows.Next() {
				var id uuid.UUID
				if err := rows.Scan(&id); err != nil {
					return err
				}
				linked = append(linked, id)
			}
			return rows.Err()
		})
		if errors.Is(err, pgx.ErrNoRows) {
			continue // deleted since
		}
		if err != nil {
			return &plan, err
		}
		ext := ".md"
		if p.Format == FormatText {
			ext = ".txt"
		}
		sub := dir(p.SiteID)
		if p.DeviceID != nil {
			sub += "/devices"
		}
		name := unique(sub + "/" + exportName(p.Title) + ext)
		fw, err := zw.Create(name)
		if err != nil {
			return &plan, err
		}
		if _, err := io.WriteString(fw, body); err != nil {
			return &plan, err
		}
		m.Pages = append(m.Pages, manifestPage{ID: p.ID, SiteID: p.SiteID, DeviceID: p.DeviceID, Title: p.Title, Format: p.Format,
			Section: p.Section, Pinned: p.Pinned, Revisions: revs, Assets: linked, File: name, UpdatedAt: p.UpdatedAt})
	}
	for _, a := range files {
		sub := dir(a.SiteID)
		if a.DeviceID != nil {
			sub += "/devices"
		}
		sub += "/files"
		mf := manifestFile{ID: a.ID, Subject: a.Subject, SiteID: a.SiteID, Name: a.Name, ContentType: a.ContentType, Size: a.Size}
		switch {
		case a.PageID != nil:
			mf.SubjectID = a.PageID
		case a.AssetID != nil:
			mf.SubjectID = a.AssetID
		case a.DeviceID != nil:
			mf.SubjectID = a.DeviceID
		}
		st, err := s.openForExport(ctx, c, a.ID)
		if err != nil {
			continue // trashed, or hidden from the caller, since the list
		}
		name := unique(sub + "/" + exportName(a.Name))
		fw, err := zw.Create(name)
		if err == nil {
			err = st.Copy(ctx, fw)
		}
		st.Close()
		if err != nil {
			return &plan, err
		}
		mf.File = name
		m.Attachments = append(m.Attachments, mf)
	}
	mw, err := zw.Create("manifest.json")
	if err != nil {
		return &plan, err
	}
	enc := json.NewEncoder(mw)
	enc.SetIndent("", "  ")
	if err := enc.Encode(m); err != nil {
		return &plan, err
	}
	return &plan, zw.Close()
}

// openForExport is Open for a file inside an export: the export's own
// record covers the files, so each is not recorded as a download.
func (s *Service) openForExport(ctx context.Context, c access.Caller, id uuid.UUID) (*Stream, error) {
	release, ok := s.attach.reads.take(c.Actor.ID)
	if !ok {
		return nil, busy("downloads")
	}
	a, err := s.GetAttachment(ctx, c, id)
	if err != nil {
		release()
		return nil, err
	}
	if a.DeletedAt != nil {
		release()
		return nil, apperr.NotFound()
	}
	return &Stream{Attachment: *a, svc: s, scope: c.Scope, release: release}, nil
}
