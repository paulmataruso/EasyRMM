// Package search is the console's universal search (ADR-0141): one query over
// every kind of record. It has no access rules of its own. Each kind is read
// through the record's own list, or with the same row-level security and the
// same permission check as that list.
package search

import (
	"context"
	"slices"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/tenancy"
	"github.com/paulmataruso/easyrmm/server/internal/users"
)

// Limits of a query. PerKind results of a kind are returned; the rest are
// counted, up to scan.
const (
	MinQueryLength = 2
	MaxQueryLength = 200
	PerKind        = 8
	scan           = 200
)

// Kinds of result, in the order the groups are returned.
const (
	KindDevice       = "device"
	KindOrganization = "organization"
	KindSite         = "site"
	KindGroup        = "group"
	KindScript       = "script"
	KindJob          = "job"
	KindAlert        = "alert"
	KindPage         = "page"
	KindCredential   = "credential"
	KindReference    = "reference"
	KindContact      = "contact"
	KindAsset        = "asset"
	KindField        = "field"
	KindUser         = "user"
)

// Query is a universal search. The context IDs say where the person is: that
// organization's results come first, and with Only are the only ones.
type Query struct {
	Q              string
	OrganizationID uuid.UUID
	SiteID         uuid.UUID
	GroupID        uuid.UUID
	DeviceID       uuid.UUID
	Only           bool
}

// Item is one result. The console makes its link from the kind and the IDs.
type Item struct {
	Kind             string     `json:"kind"`
	ID               uuid.UUID  `json:"id"`
	Name             string     `json:"name"`
	Detail           string     `json:"detail,omitempty"`
	OrganizationID   *uuid.UUID `json:"organizationId,omitempty"`
	OrganizationName string     `json:"organizationName,omitempty"`
	SiteID           *uuid.UUID `json:"siteId,omitempty"`
	SiteName         string     `json:"siteName,omitempty"`
	DeviceID         *uuid.UUID `json:"deviceId,omitempty"`
	// Subject says whose a custom field's value is, as in docs.SearchHit.
	Subject string `json:"subject,omitempty"`
}

// Group is the results of one kind. More counts those not returned; Capped
// says there are more than were counted.
type Group struct {
	Kind   string `json:"kind"`
	Items  []Item `json:"items"`
	More   int    `json:"more"`
	Capped bool   `json:"capped"`
}

// Ref names the organization the person is in.
type Ref struct {
	ID   uuid.UUID `json:"id"`
	Name string    `json:"name"`
}

// Result is what a search finds.
type Result struct {
	Groups       []Group `json:"groups"`
	Organization *Ref    `json:"organization"`
}

// Service searches.
type Service struct {
	db      *database.DB
	tenancy *tenancy.Service
	jobs    *jobs.Service
	users   *users.Service
	docs    *docs.Service
}

// NewService returns a Service over the record services whose lists it reads.
func NewService(db *database.DB, t *tenancy.Service, j *jobs.Service, u *users.Service, d *docs.Service) *Service {
	return &Service{db: db, tenancy: t, jobs: j, users: u, docs: d}
}

// run is one search: the query, the organization preferred, and the names
// the caller can see, for saying where a result lives.
type run struct {
	c      access.Caller
	q      string
	prefer uuid.UUID
	only   bool
	orgs   map[uuid.UUID]string
	sites  map[uuid.UUID]string
}

func clean(q string) (string, error) {
	q = strings.TrimSpace(q)
	n := utf8.RuneCountInString(q)
	switch {
	case n < MinQueryLength:
		return "", apperr.Invalid("q", "Type at least two characters.")
	case n > MaxQueryLength:
		return "", apperr.Invalid("q", "Use at most 200 characters.")
	case !utf8.ValidString(q) || strings.IndexFunc(q, unicode.IsControl) >= 0:
		return "", apperr.Invalid("q", "Use plain text.")
	}
	return q, nil
}

// Search finds records of every kind the caller may see.
func (s *Service) Search(ctx context.Context, c access.Caller, q Query) (*Result, error) {
	text, err := clean(q.Q)
	if err != nil {
		return nil, err
	}
	r := &run{c: c, q: text, orgs: map[uuid.UUID]string{}, sites: map[uuid.UUID]string{}}
	found := map[string][]Item{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := r.places(ctx, tx, q); err != nil {
			return err
		}
		for _, f := range []func(context.Context, pgx.Tx, map[string][]Item) error{r.devices, r.groups, r.jobs, r.alerts, r.credentials, r.contacts, r.assets} {
			if err := f(ctx, tx, found); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	if err := s.fromLists(ctx, r, found); err != nil {
		return nil, err
	}
	res := &Result{Groups: []Group{}}
	if name, ok := r.orgs[r.prefer]; ok {
		res.Organization = &Ref{ID: r.prefer, Name: name}
	}
	for _, kind := range []string{KindDevice, KindOrganization, KindSite, KindGroup, KindScript, KindJob, KindAlert,
		KindPage, KindCredential, KindReference, KindContact, KindAsset, KindField, KindUser} {
		if g, ok := r.group(kind, found[kind]); ok {
			res.Groups = append(res.Groups, g)
		}
	}
	return res, nil
}

// group puts the preferred organization's items first, keeps only them (and
// what belongs to no organization) when asked, and cuts to PerKind.
func (r *run) group(kind string, items []Item) (Group, bool) {
	rank := func(i Item) int {
		if i.OrganizationID != nil && *i.OrganizationID == r.prefer {
			return 0
		}
		return 1
	}
	capped := len(items) >= scan
	if r.only {
		items = slices.DeleteFunc(items, func(i Item) bool { return i.OrganizationID != nil && *i.OrganizationID != r.prefer })
	}
	if len(items) == 0 {
		return Group{}, false
	}
	if r.prefer != uuid.Nil {
		slices.SortStableFunc(items, func(a, b Item) int { return rank(a) - rank(b) })
	}
	g := Group{Kind: kind, Capped: capped}
	if len(items) > PerKind {
		g.More = len(items) - PerKind
		items = items[:PerKind]
	}
	for i := range items {
		x := &items[i]
		if x.OrganizationID != nil {
			x.OrganizationName = r.orgs[*x.OrganizationID]
		}
		if x.SiteID != nil {
			x.SiteName = r.sites[*x.SiteID]
		}
	}
	g.Items = items
	return g, true
}

// places reads the organization and site names row-level security shows, and
// the organization the person is in.
func (r *run) places(ctx context.Context, tx pgx.Tx, q Query) error {
	for _, t := range []struct {
		sql string
		m   map[uuid.UUID]string
	}{{`SELECT id, name FROM organizations WHERE NOT system`, r.orgs}, {`SELECT id, name FROM sites`, r.sites}} {
		rows, err := tx.Query(ctx, t.sql)
		if err != nil {
			return err
		}
		var id uuid.UUID
		var name string
		if _, err := pgx.ForEachRow(rows, []any{&id, &name}, func() error { t.m[id] = name; return nil }); err != nil {
			return err
		}
	}
	// A record the caller cannot see gives no organization.
	err := tx.QueryRow(ctx, `SELECT coalesce(
			(SELECT id FROM organizations WHERE id = $1),
			(SELECT organization_id FROM sites WHERE id = $2),
			(SELECT organization_id FROM device_groups WHERE id = $3),
			(SELECT organization_id FROM devices WHERE id = $4),
			'00000000-0000-0000-0000-000000000000'::uuid)`,
		q.OrganizationID, q.SiteID, q.GroupID, q.DeviceID).Scan(&r.prefer)
	if err != nil {
		return err
	}
	r.only = q.Only && r.prefer != uuid.Nil
	return nil
}

// each runs a query of one kind's matches. $1 is the text, $2 the preferred
// organization (whose rows come first, so that the limit does not drop them)
// and $3 the limit.
func (r *run) each(ctx context.Context, tx pgx.Tx, sql string, scans []any, row func()) error {
	rows, err := tx.Query(ctx, sql, r.q, r.prefer, scan)
	if err != nil {
		return err
	}
	_, err = pgx.ForEachRow(rows, scans, func() error { row(); return nil })
	return err
}

// has is true when the column holds the query.
func has(column string) string { return `strpos(lower(` + column + `), lower($1)) > 0` }

// devices are those of the devices list: no Quick Assist devices, and
// device.view at the device's site.
func (r *run) devices(ctx context.Context, tx pgx.Tx, found map[string][]Item) error {
	var id, org, site uuid.UUID
	var name, hostname, serial, address string
	return r.each(ctx, tx, `SELECT id, organization_id, site_id, name, hostname, serial, address FROM (
			SELECT d.id, d.organization_id, d.site_id, d.name, d.hostname,
				coalesce(CASE WHEN `+has(`i.data->'system'->>'serial'`)+` THEN i.data->'system'->>'serial' END, '') AS serial,
				coalesce((SELECT a.v FROM jsonb_array_elements(CASE WHEN jsonb_typeof(i.data->'interfaces') = 'array' THEN i.data->'interfaces' ELSE '[]' END) n,
					jsonb_array_elements_text(CASE WHEN jsonb_typeof(n->'addresses') = 'array' THEN n->'addresses' ELSE '[]' END) a(v)
					WHERE `+has(`a.v`)+` LIMIT 1), '') AS address
			FROM devices d LEFT JOIN device_inventory i ON i.device_id = d.id
			WHERE NOT d.quick_assist) x
		WHERE `+has(`name`)+` OR `+has(`hostname`)+` OR serial <> '' OR address <> ''
		ORDER BY organization_id = $2 DESC, lower(name), id LIMIT $3`,
		[]any{&id, &org, &site, &name, &hostname, &serial, &address}, func() {
			if !r.c.Can(rbac.PermDeviceView, rbac.Site(org, site)) {
				return
			}
			var detail []string
			if hostname != "" && !strings.EqualFold(hostname, name) {
				detail = append(detail, hostname)
			}
			if serial != "" {
				detail = append(detail, "Serial "+serial)
			}
			if address != "" {
				detail = append(detail, address)
			}
			found[KindDevice] = append(found[KindDevice], Item{Kind: KindDevice, ID: id, Name: name, Detail: strings.Join(detail, " · "), OrganizationID: ptr(org), SiteID: ptr(site)})
		})
}

// groups are those a site lists: row-level security alone.
func (r *run) groups(ctx context.Context, tx pgx.Tx, found map[string][]Item) error {
	var id, org, site uuid.UUID
	var name string
	return r.each(ctx, tx, `SELECT g.id, g.organization_id, g.site_id, g.name FROM device_groups g JOIN sites s ON s.id = g.site_id
		WHERE s.kind = 'normal' AND `+has(`g.name`)+`
		ORDER BY g.organization_id = $2 DESC, lower(g.name), g.id LIMIT $3`,
		[]any{&id, &org, &site, &name}, func() {
			found[KindGroup] = append(found[KindGroup], Item{Kind: KindGroup, ID: id, Name: name, OrganizationID: ptr(org), SiteID: ptr(site)})
		})
}

// jobs are those of the job list: job.view somewhere, row-level security over
// the runs, and no hidden jobs. A job is in an organization or a site when
// every run the caller sees is.
func (r *run) jobs(ctx context.Context, tx pgx.Tx, found map[string][]Item) error {
	if !r.c.CanAnywhere(rbac.PermJobView) {
		return nil
	}
	var id uuid.UUID
	var name, device, day string
	var org, site *uuid.UUID
	var devices int
	return r.each(ctx, tx, `SELECT j.id, j.script_name, to_char(j.created_at, 'YYYY-MM-DD'), x.devices, x.device, x.org, x.site
		FROM jobs j JOIN LATERAL (
			SELECT count(DISTINCT r.device_id)::int AS devices, coalesce(min(d.name), '') AS device,
				CASE WHEN count(DISTINCT r.organization_id) = 1 THEN min(r.organization_id::text)::uuid END AS org,
				CASE WHEN count(DISTINCT r.site_id) = 1 THEN min(r.site_id::text)::uuid END AS site
			FROM job_runs r LEFT JOIN devices d ON d.id = r.device_id WHERE r.job_id = j.id
		) x ON x.devices > 0
		WHERE NOT j.hidden AND `+has(`j.script_name`)+`
		ORDER BY EXISTS (SELECT 1 FROM job_runs p WHERE p.job_id = j.id AND p.organization_id = $2) DESC, j.created_at DESC, j.id LIMIT $3`,
		[]any{&id, &name, &day, &devices, &device, &org, &site}, func() {
			on := device
			if devices > 1 {
				on = strconv.Itoa(devices) + " devices"
			}
			found[KindJob] = append(found[KindJob], Item{Kind: KindJob, ID: id, Name: name, Detail: day + " · " + on, OrganizationID: clone(org), SiteID: clone(site)})
		})
}

// alerts are the unresolved ones, with alert.view at the device's site, as in
// the alert list.
func (r *run) alerts(ctx context.Context, tx pgx.Tx, found map[string][]Item) error {
	var id, org, site, dev uuid.UUID
	var name, device string
	return r.each(ctx, tx, `SELECT a.id, d.organization_id, d.site_id, a.device_id, a.name, d.name
		FROM alerts a JOIN devices d ON d.id = a.device_id
		WHERE a.status <> 'resolved' AND (`+has(`a.name`)+` OR `+has(`d.name`)+`)
		ORDER BY d.organization_id = $2 DESC, a.seq DESC LIMIT $3`,
		[]any{&id, &org, &site, &dev, &name, &device}, func() {
			if r.c.Can(rbac.PermAlertView, rbac.Site(org, site)) {
				found[KindAlert] = append(found[KindAlert], Item{Kind: KindAlert, ID: id, Name: name, Detail: device, OrganizationID: ptr(org), SiteID: ptr(site), DeviceID: ptr(dev)})
			}
		})
}

func level(org uuid.UUID, site *uuid.UUID) rbac.Resource {
	if site == nil {
		return rbac.Org(org)
	}
	return rbac.Site(org, *site)
}

// credentials are matched by name, and by user name only for those who may
// read it (doc.credential_reveal): otherwise a match would give it away.
// Nothing sealed is read. Password manager references are matched by name.
func (r *run) credentials(ctx context.Context, tx pgx.Tx, found map[string][]Item) error {
	var id, org uuid.UUID
	var site *uuid.UUID
	var name, username string
	var named bool
	err := r.each(ctx, tx, `SELECT c.id, c.organization_id, c.site_id, c.name, c.username, `+has(`c.name`)+`
		FROM credentials c WHERE c.kind <> 'ssh_host_key' AND (`+has(`c.name`)+` OR `+has(`c.username`)+`)
		ORDER BY c.organization_id = $2 DESC, lower(c.name), c.id LIMIT $3`,
		[]any{&id, &org, &site, &name, &username, &named}, func() {
			at := level(org, site)
			reveal := r.c.Can(rbac.PermDocCredentialReveal, at)
			if !r.c.Can(rbac.PermDocView, at) || (!named && !reveal) {
				return
			}
			x := Item{Kind: KindCredential, ID: id, Name: name, OrganizationID: ptr(org), SiteID: clone(site)}
			if reveal {
				x.Detail = username
			}
			found[KindCredential] = append(found[KindCredential], x)
		})
	if err != nil {
		return err
	}
	return r.each(ctx, tx, `SELECT id, organization_id, site_id, name FROM credential_references WHERE `+has(`name`)+`
		ORDER BY organization_id = $2 DESC, lower(name), id LIMIT $3`,
		[]any{&id, &org, &site, &name}, func() {
			if r.c.Can(rbac.PermDocView, level(org, site)) {
				found[KindReference] = append(found[KindReference], Item{Kind: KindReference, ID: id, Name: name, OrganizationID: ptr(org), SiteID: clone(site)})
			}
		})
}

// contacts are matched by name and e-mail address, with doc.view at their
// level.
func (r *run) contacts(ctx context.Context, tx pgx.Tx, found map[string][]Item) error {
	var id, org uuid.UUID
	var site *uuid.UUID
	var name, email string
	return r.each(ctx, tx, `SELECT id, organization_id, site_id, name, email FROM contacts
		WHERE `+has(`name`)+` OR `+has(`email`)+`
		ORDER BY organization_id = $2 DESC, lower(name), id LIMIT $3`,
		[]any{&id, &org, &site, &name, &email}, func() {
			if r.c.Can(rbac.PermDocView, level(org, site)) {
				found[KindContact] = append(found[KindContact], Item{Kind: KindContact, ID: id, Name: name, Detail: email, OrganizationID: ptr(org), SiteID: clone(site)})
			}
		})
}

// assets are matched by name, model, serial number and tag, with doc.view at
// their site.
func (r *run) assets(ctx context.Context, tx pgx.Tx, found map[string][]Item) error {
	var id, org, site uuid.UUID
	var dev *uuid.UUID
	var name, model, serial string
	return r.each(ctx, tx, `SELECT a.id, a.organization_id, a.site_id, a.device_id,
			coalesce(nullif(a.name, ''), d.name, nullif(a.model, ''), a.serial_number), a.model, a.serial_number
		FROM assets a LEFT JOIN devices d ON d.id = a.device_id
		WHERE `+has(`a.name`)+` OR `+has(`a.model`)+` OR `+has(`a.serial_number`)+` OR `+has(`a.asset_tag`)+`
		ORDER BY a.organization_id = $2 DESC, 5, a.id LIMIT $3`,
		[]any{&id, &org, &site, &dev, &name, &model, &serial}, func() {
			if !r.c.Can(rbac.PermDocView, rbac.Site(org, site)) {
				return
			}
			detail := model
			if serial != "" {
				detail = strings.TrimPrefix(detail+" · "+serial, " · ")
			}
			found[KindAsset] = append(found[KindAsset], Item{Kind: KindAsset, ID: id, Name: name, Detail: detail, OrganizationID: ptr(org), SiteID: ptr(site), DeviceID: clone(dev)})
		})
}

// fromLists reads the kinds whose own services already search: their scoping
// is used as it is.
func (s *Service) fromLists(ctx context.Context, r *run, found map[string][]Item) error {
	orgs, err := s.tenancy.ListOrganizations(ctx, r.c, r.q)
	if err != nil {
		return err
	}
	for _, o := range orgs {
		found[KindOrganization] = append(found[KindOrganization], Item{Kind: KindOrganization, ID: o.ID, Name: o.Name, OrganizationID: ptr(o.ID)})
	}
	sites, err := s.tenancy.ListSites(ctx, r.c, uuid.Nil, r.q)
	if err != nil {
		return err
	}
	for _, x := range sites {
		found[KindSite] = append(found[KindSite], Item{Kind: KindSite, ID: x.ID, Name: x.Name, OrganizationID: ptr(x.OrganizationID)})
	}
	scripts, err := s.jobs.ListScripts(ctx, r.c, jobs.ScriptQuery{Search: r.q})
	if err != nil {
		return err
	}
	for _, x := range scripts {
		found[KindScript] = append(found[KindScript], Item{Kind: KindScript, ID: x.ID, Name: x.Name, Detail: x.Description,
			OrganizationID: clone(x.OrganizationID), SiteID: clone(x.SiteID)})
	}
	if r.c.IsSystem() || !r.c.Principal.Scope(rbac.PermUserView).Empty() {
		q := users.ListQuery{Search: r.q, Limit: scan}
		if r.only {
			q.OrganizationID = r.prefer
		}
		list, _, err := s.users.List(ctx, r.c, q)
		if err != nil {
			return err
		}
		for _, u := range list {
			found[KindUser] = append(found[KindUser], Item{Kind: KindUser, ID: u.ID, Name: u.DisplayName, Detail: u.Email})
		}
	}
	return s.documentation(ctx, r, found)
}

// documentation adds pages and custom field values as the documentation
// search finds them (ADR-0066): words of at least three characters. A query
// it does not take finds none.
func (s *Service) documentation(ctx context.Context, r *run, found map[string][]Item) error {
	if _, err := docs.QueryWords(r.q); err != nil {
		return nil //nolint:nilerr // too short or too many words for the documentation is not this search's error
	}
	seen := map[uuid.UUID]bool{}
	add := func(res *docs.SearchResult) {
		for _, h := range res.Hits {
			if seen[h.ID] || (h.Kind != docs.HitPage && h.Kind != docs.HitField) {
				continue
			}
			seen[h.ID] = true
			x := Item{Kind: KindPage, ID: h.ID, Name: h.Title, OrganizationID: ptr(h.OrganizationID), SiteID: clone(h.SiteID), DeviceID: clone(h.DeviceID)}
			if h.Kind == docs.HitField {
				x.Kind, x.Subject, x.Detail = KindField, h.Subject, strings.TrimPrefix(h.SubjectName+": "+h.Excerpt, ": ")
			}
			found[x.Kind] = append(found[x.Kind], x)
		}
	}
	// The preferred organization is asked for on its own, so that the 50 of
	// everything do not crowd it out. Without doc.view there, it has none.
	if r.prefer != uuid.Nil && r.c.CanInOrg(rbac.PermDocView, r.prefer) {
		res, err := s.docs.Search(ctx, r.c, docs.SearchQuery{Q: r.q, OrgID: &r.prefer})
		if err != nil {
			return err
		}
		add(res)
	}
	if r.only {
		return nil
	}
	res, err := s.docs.Search(ctx, r.c, docs.SearchQuery{Q: r.q})
	if err != nil {
		return err
	}
	add(res)
	return nil
}

func ptr(id uuid.UUID) *uuid.UUID { return &id }

// clone copies an ID that a scan reuses for the next row.
func clone(id *uuid.UUID) *uuid.UUID {
	if id == nil {
		return nil
	}
	return ptr(*id)
}
