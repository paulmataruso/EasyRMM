package trmmimport

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/tenancy"
)

// The preview and the import are one function (ADR-0123, section 3): the
// preview runs the real import in a transaction that is rolled back, as the
// CSV import does (ADR-0066), so it shows exactly what Import will do.

// PlanInput is what the person chose in the preview, each map by TRMM's ID
// (join.go). Sites says which existing site, in any organization, a TRMM site
// goes to; NewSiteOrganizations in which organization its new site is made,
// by ID, or NewOrganization for one named after the client; Organizations
// each client's default organization for its new sites.
type PlanInput struct {
	Timezones            map[string]string `json:"timezones"`
	Organizations        map[string]string `json:"organizations"`
	Sites                map[string]string `json:"sites"`
	NewSiteOrganizations map[string]string `json:"newSiteOrganizations"`
}

// Actions on a client or a site.
const (
	ActionCreate = "create"
	// ActionJoin is an existing organization or site that the client or site
	// joins, of the same name ignoring case or chosen by the person: shown,
	// never merged silently.
	ActionJoin = "join"
	// ActionLinked is one an earlier import made or joined, found by TRMM's
	// ID; its EasyRMM name is kept.
	ActionLinked = "linked"
)

// Changes to an expected computer.
const (
	ChangeNew       = "new"
	ChangeUpdated   = "updated"
	ChangeUnchanged = "unchanged"
)

// PlanComputer is one computer of a site, as the import sorts it.
type PlanComputer struct {
	TRMMAgentID     string     `json:"trmmAgentId"`
	Hostname        string     `json:"hostname"`
	Serial          string     `json:"serial"`
	MonitoringType  string     `json:"monitoringType"`
	Platform        string     `json:"platform"`
	Arch            string     `json:"arch"`
	OperatingSystem string     `json:"operatingSystem"`
	Status          string     `json:"status"`
	LastSeen        *time.Time `json:"lastSeen"`
	Sort            Sort       `json:"sort"`
	Reason          string     `json:"reason"`
	Change          string     `json:"change"`
	// ExpectedComputerID is null in a preview for a computer not imported yet.
	ExpectedComputerID *uuid.UUID `json:"expectedComputerId"`
	// DeviceID is the EasyRMM device it is, for Already in EasyRMM.
	DeviceID *uuid.UUID `json:"deviceId"`
}

// GoneComputer is a computer an earlier import listed that TRMM no longer
// has in the site. Nothing is deleted.
type GoneComputer struct {
	ExpectedComputerID uuid.UUID `json:"expectedComputerId"`
	TRMMAgentID        string    `json:"trmmAgentId"`
	Hostname           string    `json:"hostname"`
}

// SortCounts counts a site's computers by sort.
type SortCounts struct {
	CanMove   int `json:"canMove"`
	Already   int `json:"already"`
	Stays     int `json:"stays"`
	Offline   int `json:"offline"`
	NeedsLook int `json:"needsLook"`
	Gone      int `json:"gone"`
}

func (c *SortCounts) add(s Sort) {
	switch s {
	case SortCanMove:
		c.CanMove++
	case SortAlready:
		c.Already++
	case SortStays:
		c.Stays++
	case SortOffline:
		c.Offline++
	case SortNeedsLook:
		c.NeedsLook++
	}
}

// PlanSite is a TRMM site and the EasyRMM site it becomes or joins.
type PlanSite struct {
	TRMMSiteID int64  `json:"trmmSiteId"`
	TRMMName   string `json:"trmmName"`
	Action     string `json:"action"`
	// Chosen is a join the person chose, not a same-name match.
	Chosen   bool       `json:"chosen"`
	SiteID   *uuid.UUID `json:"siteId"`
	Name     string     `json:"name"`
	Timezone string     `json:"timezone"`
	// The organization the site is in; OrganizationNew is one this import
	// makes, whose ID a preview does not give.
	OrganizationID   *uuid.UUID `json:"organizationId"`
	OrganizationName string     `json:"organizationName"`
	OrganizationNew  bool       `json:"organizationNew"`
	// TimezoneFrom: chosen, computers (most of them report it), site (an
	// existing site keeps its own) or default (UTC: none reported one).
	TimezoneFrom string         `json:"timezoneFrom"`
	Counts       SortCounts     `json:"counts"`
	Computers    []PlanComputer `json:"computers"`
	Gone         []GoneComputer `json:"gone"`
}

// PlanOrg is a TRMM client, its sites, and the client's default organization:
// the one its new sites are made in unless the person chose otherwise.
type PlanOrg struct {
	TRMMClientID   int64      `json:"trmmClientId"`
	TRMMName       string     `json:"trmmName"`
	Action         string     `json:"action"`
	Chosen         bool       `json:"chosen"`
	OrganizationID *uuid.UUID `json:"organizationId"`
	Name           string     `json:"name"`
	// Used is whether a site of the client is in the default organization.
	// One that no site uses is not made, and the client is not linked to it.
	Used  bool       `json:"used"`
	Sites []PlanSite `json:"sites"`
}

// PlanCounts are the plan's totals, as the import's audit record has them.
type PlanCounts struct {
	OrganizationsCreated int `json:"organizationsCreated"`
	OrganizationsJoined  int `json:"organizationsJoined"`
	OrganizationsLinked  int `json:"organizationsLinked"`
	SitesCreated         int `json:"sitesCreated"`
	SitesJoined          int `json:"sitesJoined"`
	SitesLinked          int `json:"sitesLinked"`
	Computers            int `json:"computers"`
	ComputersNew         int `json:"computersNew"`
	ComputersUpdated     int `json:"computersUpdated"`
	Already              int `json:"already"`
	Gone                 int `json:"gone"`
}

func (p PlanCounts) asMap() map[string]int {
	b, _ := json.Marshal(p)
	m := map[string]int{}
	_ = json.Unmarshal(b, &m)
	return m
}

// Plan is what Import does, or with Applied false what it would do.
type Plan struct {
	ImportID      uuid.UUID  `json:"importId"`
	Applied       bool       `json:"applied"`
	Organizations []PlanOrg  `json:"organizations"`
	Counts        PlanCounts `json:"counts"`
	// made are the organizations and sites this run made.
	made map[uuid.UUID]bool
}

// fetchedSite is one allowed site as TRMM answers it now.
type fetchedSite struct {
	site   ChosenSite
	agents []TRMMAgent
	// zone is the most common time zone of its computers, "" when unknown.
	zone string
}

var errRolledBack = errors.New("trmmimport: dry run rolled back")

// Preview runs the import and rolls it back.
func (s *Service) Preview(ctx context.Context, c access.Caller, id uuid.UUID, in PlanInput, key string) (*Plan, error) {
	return s.run(ctx, c, id, in, key, true)
}

// Import makes the organizations, sites and expected computers.
func (s *Service) Import(ctx context.Context, c access.Caller, id uuid.UUID, in PlanInput, key string) (*Plan, error) {
	return s.run(ctx, c, id, in, key, false)
}

func (s *Service) run(ctx context.Context, c access.Caller, id uuid.UUID, in PlanInput, key string, dryRun bool) (*Plan, error) {
	imp, err := s.GetImport(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if len(imp.Sites) == 0 {
		return nil, apperr.Conflict("trmm_no_sites", "Choose the sites to import first.")
	}
	zones := map[int64]string{}
	for k, v := range in.Timezones {
		sid, err := strconv.ParseInt(k, 10, 64)
		v = strings.TrimSpace(v)
		if err != nil || v == "" {
			continue
		}
		if !tenancy.ValidTimezone(v) {
			return nil, apperr.Invalid("timezones", fmt.Sprintf("%q is not a time zone; choose one from the list, such as Europe/London.", v))
		}
		zones[sid] = v
	}
	picks, err := parseChoices(in)
	if err != nil {
		return nil, err
	}
	cl, err := s.client(imp.Address, imp.pin, key)
	if err != nil {
		return nil, err
	}
	fetched, err := s.fetch(ctx, c, cl, imp, zones, picks)
	if err != nil {
		return nil, err
	}
	var plan *Plan
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		if plan, err = s.apply(ctx, tx, c, imp, fetched, zones, picks); err != nil {
			return err
		}
		if dryRun {
			return errRolledBack
		}
		counts, _ := json.Marshal(plan.Counts.asMap())
		if _, err := tx.Exec(ctx, `UPDATE trmm_imports SET imported_at = $2, import_counts = $3 WHERE id = $1`, id, s.now(), counts); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionImport, Outcome: audit.Success, TargetType: "trmm_import",
			TargetID: id.String(), Details: planDetails(imp, plan, picks)})
	})
	if database.IsUniqueViolation(err) {
		return nil, apperr.Conflict("trmm_import_raced", "An organization or site of this import was made elsewhere just now. Preview again.")
	}
	if err != nil && !errors.Is(err, errRolledBack) {
		return nil, err
	}
	if dryRun {
		plan.forget()
		err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, `UPDATE trmm_imports SET previewed_at = $2 WHERE id = $1`, id, s.now()); err != nil {
				return err
			}
			return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionPreview, Outcome: audit.Success, TargetType: "trmm_import",
				TargetID: id.String(), Details: planDetails(imp, plan, picks)})
		})
		if err != nil {
			return nil, err
		}
		return plan, nil
	}
	plan.Applied = true
	if plan.Counts.OrganizationsCreated+plan.Counts.SitesCreated > 0 {
		s.changed()
	}
	return plan, nil
}

func planDetails(imp *Import, p *Plan, picks choices) map[string]any {
	d := map[string]any{"address": imp.Address, "trmmSites": imp.siteIDs()}
	for k, v := range p.Counts.asMap() {
		d[k] = v
	}
	if len(picks.orgs) > 0 {
		d["chosenOrganizations"] = picks.orgs
	}
	if len(picks.sites) > 0 {
		d["chosenSites"] = picks.sites
	}
	if len(picks.newIn) > 0 {
		m := map[int64]string{}
		for site, org := range picks.newIn {
			m[site] = NewOrganization
			if org != uuid.Nil {
				m[site] = org.String()
			}
		}
		d["chosenNewSiteOrganizations"] = m
	}
	return d
}

// forget drops the IDs a rolled-back preview made up, also where a second
// client or site used what the preview had just made.
func (p *Plan) forget() {
	drop := func(id **uuid.UUID) {
		if *id != nil && p.made[**id] {
			*id = nil
		}
	}
	for i := range p.Organizations {
		o := &p.Organizations[i]
		drop(&o.OrganizationID)
		for j := range o.Sites {
			st := &o.Sites[j]
			drop(&st.OrganizationID)
			drop(&st.SiteID)
			for k := range st.Computers {
				if st.Computers[k].Change == ChangeNew {
					st.Computers[k].ExpectedComputerID = nil
				}
			}
		}
	}
}

// fetch reads every allowed site's computers from TRMM, and the time zones of
// the sites that will be made and have none chosen. Nothing here holds a
// transaction open while TRMM answers.
func (s *Service) fetch(ctx context.Context, c access.Caller, cl *Client, imp *Import, zones map[int64]string, picks choices) ([]fetchedSite, error) {
	vis, err := visible(ctx, cl, imp.Sites)
	if err != nil {
		return nil, err
	}
	now := map[int64]ChosenSite{}
	for _, vc := range vis.Clients {
		for _, vs := range vc.Sites {
			now[vs.ID] = ChosenSite{ID: vs.ID, Name: vs.Name, ClientID: vc.ID, ClientName: vc.Name}
		}
	}
	current := make([]ChosenSite, 0, len(imp.Sites))
	for _, cs := range imp.Sites {
		cur, ok := now[cs.ID]
		if !ok {
			return nil, apperr.Conflict("trmm_site_not_visible", fmt.Sprintf(
				"TacticalRMM site %q (%d), chosen for this import, is not one this key sees now. Use a key that sees it, or choose the sites again.", cs.Name, cs.ID))
		}
		current = append(current, cur)
	}
	if err := picks.within(current); err != nil {
		return nil, err
	}
	// The sites to be made need a time zone. A choice that cannot be kept is
	// refused here, before TRMM is asked for any computer.
	exists := map[int64]bool{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		for _, cs := range current {
			def, err := s.findOrg(ctx, tx, imp.Address, cs, picks)
			if err != nil {
				return err
			}
			site, err := s.findSite(ctx, tx, imp.Address, cs, def, picks)
			if err != nil {
				return err
			}
			exists[cs.ID] = site.id != uuid.Nil
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	out := make([]fetchedSite, 0, len(imp.Sites))
	for _, cs := range imp.Sites {
		f := fetchedSite{site: now[cs.ID]}
		list, err := cl.SiteAgents(ctx, cs.ID)
		if err != nil {
			return nil, err
		}
		for _, a := range list {
			if ValidAgentID(string(a.AgentID)) {
				f.agents = append(f.agents, a)
			}
		}
		sort.Slice(f.agents, func(i, j int) bool { return f.agents[i].AgentID < f.agents[j].AgentID })
		if _, chosen := zones[cs.ID]; !chosen && !exists[cs.ID] {
			if f.zone, err = sampleZone(ctx, cl, f.agents); err != nil {
				return nil, err
			}
		}
		out = append(out, f)
	}
	return out, nil
}

// sampleZone reads a few computers' details for the IANA time zone most of
// them report (TRMM's list has none). Ties go to the first in name order.
func sampleZone(ctx context.Context, cl *Client, list []TRMMAgent) (string, error) {
	count := map[string]int{}
	for i, a := range list {
		if i >= timezoneSample {
			break
		}
		d, err := cl.Agent(ctx, string(a.AgentID))
		if isCode(err, CodeNotFound) {
			continue
		}
		if err != nil {
			return "", err
		}
		if tz := strings.TrimSpace(string(d.Timezone)); tenancy.ValidTimezone(tz) {
			count[tz]++
		}
	}
	best, n := "", 0
	for tz, k := range count {
		if k > n || (k == n && tz < best) {
			best, n = tz, k
		}
	}
	return best, nil
}

func orgName(cs ChosenSite) string {
	if n := cleanText(cs.ClientName, tenancy.MaxNameLength); n != "" {
		return n
	}
	return fmt.Sprintf("TacticalRMM client %d", cs.ClientID)
}

func siteName(cs ChosenSite) string {
	if n := cleanText(cs.Name, tenancy.MaxNameLength); n != "" {
		return n
	}
	return fmt.Sprintf("TacticalRMM site %d", cs.ID)
}

// upsertLink records what came from where.
func upsertLink(ctx context.Context, tx pgx.Tx, org uuid.UUID, site *uuid.UUID, address, kind, trmmID string, easyrmm uuid.UUID) error {
	_, err := tx.Exec(ctx, `INSERT INTO trmm_links (organization_id, site_id, address, kind, trmm_id, easyrmm_id)
		VALUES ($1, $2, $3, $4, $5, $6)
		ON CONFLICT (address, kind, trmm_id) DO UPDATE SET organization_id = EXCLUDED.organization_id, site_id = EXCLUDED.site_id,
			easyrmm_id = EXCLUDED.easyrmm_id, last_imported_at = now(), gone_at = NULL`, org, site, address, kind, trmmID, easyrmm)
	return err
}

// siteDevice is an enrolled device of a site, as matching reads it.
type siteDevice struct {
	id     uuid.UUID
	name   string
	host   string
	serial string
	token  *uuid.UUID
	linked bool
}

// siteDevices lists a site's enrolled devices with their serial, and whether
// an expected computer already has each.
func siteDevices(ctx context.Context, tx pgx.Tx, site uuid.UUID) ([]siteDevice, error) {
	rows, err := tx.Query(ctx, `SELECT d.id, d.name, d.hostname, coalesce(i.data->'system'->>'serial', ''), d.enrollment_token_id,
			EXISTS (SELECT 1 FROM trmm_expected_computers e WHERE e.device_id = d.id)
		FROM devices d LEFT JOIN device_inventory i ON i.device_id = d.id
		WHERE d.site_id = $1 AND d.enrolled_at IS NOT NULL AND d.replaced_at IS NULL AND NOT d.quick_assist
		ORDER BY d.enrolled_at, d.id`, site)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []siteDevice
	for rows.Next() {
		var d siteDevice
		if err := rows.Scan(&d.id, &d.name, &d.host, &d.serial, &d.token, &d.linked); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// sameMachine is a device with the computer's good serial and host name.
func sameMachine(devs []siteDevice, host, serial string) *siteDevice {
	if JunkSerial(serial) {
		return nil
	}
	var found *siteDevice
	for i := range devs {
		d := &devs[i]
		if d.linked || NormalHost(d.host) != NormalHost(host) || NormalSerial(d.serial) != NormalSerial(serial) {
			continue
		}
		if found != nil {
			return nil // two devices claim it: a person decides
		}
		found = d
	}
	return found
}

// roleOf is EasyRMM's role for TRMM's monitoring type.
func roleOf(monitoringType string) string {
	switch strings.ToLower(strings.TrimSpace(monitoringType)) {
	case "server":
		return "server"
	case "workstation":
		return "workstation"
	}
	return ""
}

// setRole sets the device's role from TRMM's monitoring type, unless someone
// set it in EasyRMM (ADR-0123, section 6).
func setRole(ctx context.Context, tx pgx.Tx, device uuid.UUID, monitoringType string, by *uuid.UUID) error {
	role := roleOf(monitoringType)
	if role == "" {
		return nil
	}
	_, err := tx.Exec(ctx, `UPDATE devices SET role = $2, role_set_by = $3 WHERE id = $1 AND role IS NULL`, device, role, by)
	return err
}

func userID(c access.Caller) *uuid.UUID {
	if c.Principal == nil {
		return nil
	}
	id := c.Principal.UserID
	return &id
}

// existingComputer is an expected computer an earlier import made.
type existingComputer struct {
	id                                              uuid.UUID
	site                                            uuid.UUID
	state                                           string
	hostname, serial, monType, plat, goarch, osText string
	status                                          string
	sort, reason                                    string
	gone                                            bool
	device                                          *uuid.UUID
}

// apply is the import, in tx.
func (s *Service) apply(ctx context.Context, tx pgx.Tx, c access.Caller, imp *Import, fetched []fetchedSite,
	zones map[int64]string, picks choices) (*Plan, error) {
	plan := &Plan{ImportID: imp.ID, Organizations: []PlanOrg{}, made: map[uuid.UUID]bool{}}
	// Duplicate serials and host names in two sites, across the import.
	serials := map[string]int{}
	hostSites := map[string]map[int64]bool{}
	for _, f := range fetched {
		for _, a := range f.agents {
			if sn := NormalSerial(string(a.SerialNumber)); !JunkSerial(sn) {
				serials[sn]++
			}
			h := NormalHost(string(a.Hostname))
			if hostSites[h] == nil {
				hostSites[h] = map[int64]bool{}
			}
			hostSites[h][f.site.ID] = true
		}
	}
	defaults := []match{}
	index := map[int64]int{}
	for _, f := range fetched {
		cs := f.site
		i, ok := index[cs.ClientID]
		if !ok {
			def, err := s.findOrg(ctx, tx, imp.Address, cs, picks)
			if err != nil {
				return nil, err
			}
			i = len(plan.Organizations)
			index[cs.ClientID] = i
			defaults = append(defaults, def)
			plan.Organizations = append(plan.Organizations, PlanOrg{TRMMClientID: cs.ClientID, TRMMName: cs.ClientName,
				Action: def.action, Chosen: def.chosen, Name: def.name, Sites: []PlanSite{}})
		}
		ps, err := s.applySite(ctx, tx, c, imp, f, defaults[i], zones, picks, serials, hostSites, plan)
		if err != nil {
			return nil, err
		}
		plan.Organizations[i].Sites = append(plan.Organizations[i].Sites, *ps)
	}
	for i := range plan.Organizations {
		if err := s.applyDefault(ctx, tx, imp.Address, &plan.Organizations[i], defaults[i], &plan.Counts); err != nil {
			return nil, err
		}
	}
	return plan, nil
}

// applyDefault says whether a client's default organization is used by any of
// its sites, and only then counts it and links the client to it.
func (s *Service) applyDefault(ctx context.Context, tx pgx.Tx, address string, po *PlanOrg, def match, counts *PlanCounts) error {
	id := def.id
	if id == uuid.Nil {
		// To be made: a site that needed it has made it by now.
		var err error
		if id, _, err = orgByName(ctx, tx, def.name); err != nil || id == uuid.Nil {
			return err
		}
	}
	if !slices.ContainsFunc(po.Sites, func(st PlanSite) bool { return *st.OrganizationID == id }) {
		return nil
	}
	po.Used, po.OrganizationID = true, &id
	switch def.action {
	case ActionJoin:
		counts.OrganizationsJoined++
	case ActionLinked:
		counts.OrganizationsLinked++
	}
	return upsertLink(ctx, tx, id, nil, address, "client", strconv.FormatInt(po.TRMMClientID, 10), id)
}

// makeOrganization makes the organization named after a client, with the time
// zone of the site that needed it.
func (s *Service) makeOrganization(ctx context.Context, tx pgx.Tx, c access.Caller, imp *Import, name, zone string, plan *Plan) (uuid.UUID, error) {
	var id uuid.UUID
	if err := tx.QueryRow(ctx, `INSERT INTO organizations (name, timezone) VALUES ($1, $2) RETURNING id`, name, zone).Scan(&id); err != nil {
		return uuid.Nil, err
	}
	plan.made[id] = true
	plan.Counts.OrganizationsCreated++
	return id, s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "organization.create", Outcome: audit.Success,
		OrganizationID: id, TargetType: "organization", TargetID: id.String(),
		Details: map[string]any{"name": name, "source": "trmm_import", "importId": imp.ID.String()}})
}

// elsewhere are the serials and host names of the computers already expected
// in a site from TRMM sites this import does not read: two computers going to
// one site are told apart by these.
func elsewhere(ctx context.Context, tx pgx.Tx, imp *Import, site uuid.UUID, agents []TRMMAgent) (map[string]bool, map[string]bool, error) {
	ids := make([]string, 0, len(agents))
	for _, a := range agents {
		ids = append(ids, string(a.AgentID))
	}
	rows, err := tx.Query(ctx, `SELECT serial, hostname FROM trmm_expected_computers
		WHERE site_id = $1 AND gone_at IS NULL AND NOT (address = $2 AND (trmm_site_id = ANY ($3) OR trmm_agent_id = ANY ($4)))`,
		site, imp.Address, imp.siteIDs(), ids)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	serials, hosts := map[string]bool{}, map[string]bool{}
	for rows.Next() {
		var serial, host string
		if err := rows.Scan(&serial, &host); err != nil {
			return nil, nil, err
		}
		if sn := NormalSerial(serial); !JunkSerial(sn) {
			serials[sn] = true
		}
		hosts[NormalHost(host)] = true
	}
	return serials, hosts, rows.Err()
}

func (s *Service) applySite(ctx context.Context, tx pgx.Tx, c access.Caller, imp *Import, f fetchedSite, def match,
	zones map[int64]string, picks choices, serials map[string]int, hostSites map[string]map[int64]bool, plan *Plan) (*PlanSite, error) {
	cs, counts := f.site, &plan.Counts
	m, err := s.findSite(ctx, tx, imp.Address, cs, def, picks)
	if err != nil {
		return nil, err
	}
	site, siteOrg, action := m.id, m.org, m.action
	ps := &PlanSite{TRMMSiteID: cs.ID, TRMMName: cs.Name, Action: action, Chosen: m.chosen, Computers: []PlanComputer{}, Gone: []GoneComputer{}}
	switch action {
	case ActionCreate:
		ps.Name = siteName(cs)
		ps.Timezone, ps.TimezoneFrom = zones[cs.ID], "chosen"
		if ps.Timezone == "" {
			ps.Timezone, ps.TimezoneFrom = f.zone, "computers"
		}
		if ps.Timezone == "" {
			ps.Timezone, ps.TimezoneFrom = "UTC", "default"
		}
		if siteOrg == uuid.Nil {
			if siteOrg, err = s.makeOrganization(ctx, tx, c, imp, m.orgName, ps.Timezone, plan); err != nil {
				return nil, err
			}
		}
		if err := tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name, timezone) VALUES ($1, $2, $3) RETURNING id`,
			siteOrg, ps.Name, ps.Timezone).Scan(&site); err != nil {
			return nil, err
		}
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "site.create", Outcome: audit.Success,
			OrganizationID: siteOrg, SiteID: site, TargetType: "site", TargetID: site.String(),
			Details: map[string]any{"name": ps.Name, "source": "trmm_import", "importId": imp.ID.String()}}); err != nil {
			return nil, err
		}
		plan.made[site] = true
		counts.SitesCreated++
	default:
		if err := tx.QueryRow(ctx, `SELECT name, timezone FROM sites WHERE id = $1`, site).Scan(&ps.Name, &ps.Timezone); err != nil {
			return nil, err
		}
		ps.TimezoneFrom = "site"
		if action == ActionJoin {
			counts.SitesJoined++
		} else {
			counts.SitesLinked++
		}
	}
	ps.SiteID = &site
	ps.OrganizationID, ps.OrganizationName, ps.OrganizationNew = &siteOrg, m.orgName, plan.made[siteOrg]
	if err := upsertLink(ctx, tx, siteOrg, &site, imp.Address, "site", strconv.FormatInt(cs.ID, 10), site); err != nil {
		return nil, err
	}
	devs, err := siteDevices(ctx, tx, site)
	if err != nil {
		return nil, err
	}
	otherSerials, otherHosts, err := elsewhere(ctx, tx, imp, site, f.agents)
	if err != nil {
		return nil, err
	}
	seen := make([]string, 0, len(f.agents))
	for _, a := range f.agents {
		pc, err := s.applyComputer(ctx, tx, c, imp, cs, siteOrg, site, a, devs, serials, hostSites, otherSerials, otherHosts)
		if err != nil {
			return nil, err
		}
		seen = append(seen, pc.TRMMAgentID)
		ps.Counts.add(pc.Sort)
		counts.Computers++
		switch pc.Change {
		case ChangeNew:
			counts.ComputersNew++
		case ChangeUpdated:
			counts.ComputersUpdated++
		}
		if pc.Sort == SortAlready {
			counts.Already++
			// The device is this computer's now; a second computer cannot claim it.
			for i := range devs {
				if pc.DeviceID != nil && devs[i].id == *pc.DeviceID {
					devs[i].linked = true
				}
			}
		}
		ps.Computers = append(ps.Computers, *pc)
	}
	sort.SliceStable(ps.Computers, func(i, j int) bool {
		return strings.ToLower(ps.Computers[i].Hostname) < strings.ToLower(ps.Computers[j].Hostname)
	})
	// Gone from TRMM: listed, never deleted.
	rows, err := tx.Query(ctx, `UPDATE trmm_expected_computers SET gone_at = coalesce(gone_at, $4)
		WHERE address = $1 AND trmm_site_id = $2 AND NOT (trmm_agent_id = ANY ($3))
		RETURNING id, trmm_agent_id, hostname`, imp.Address, cs.ID, seen, s.now())
	if err != nil {
		return nil, err
	}
	var goneAgents []string
	for rows.Next() {
		var g GoneComputer
		if err := rows.Scan(&g.ExpectedComputerID, &g.TRMMAgentID, &g.Hostname); err != nil {
			rows.Close()
			return nil, err
		}
		ps.Gone = append(ps.Gone, g)
		goneAgents = append(goneAgents, g.TRMMAgentID)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if len(goneAgents) > 0 {
		if _, err := tx.Exec(ctx, `UPDATE trmm_links SET gone_at = coalesce(gone_at, $3) WHERE address = $1 AND kind = 'agent' AND trmm_id = ANY ($2)`,
			imp.Address, goneAgents, s.now()); err != nil {
			return nil, err
		}
	}
	ps.Counts.Gone = len(ps.Gone)
	counts.Gone += len(ps.Gone)
	return ps, nil
}

func (s *Service) applyComputer(ctx context.Context, tx pgx.Tx, c access.Caller, imp *Import, cs ChosenSite, org, site uuid.UUID,
	a TRMMAgent, devs []siteDevice, serials map[string]int, hostSites map[string]map[int64]bool,
	otherSerials, otherHosts map[string]bool) (*PlanComputer, error) {
	pc := &PlanComputer{
		TRMMAgentID:     string(a.AgentID),
		Hostname:        cleanText(string(a.Hostname), 255),
		Serial:          cleanText(string(a.SerialNumber), 200),
		MonitoringType:  roleOf(string(a.MonitoringType)),
		Platform:        cleanText(strings.ToLower(string(a.Plat)), 40),
		Arch:            cleanText(strings.ToLower(string(a.Goarch)), 40),
		OperatingSystem: cleanText(string(a.OperatingSystem), 300),
		Status:          cleanText(strings.ToLower(string(a.Status)), 40),
		LastSeen:        parseTime(a.LastSeen),
	}
	if pc.Hostname == "" {
		pc.Hostname = pc.TRMMAgentID
	}
	var ex existingComputer
	err := tx.QueryRow(ctx, `SELECT id, site_id, state, hostname, serial, monitoring_type, plat, goarch, operating_system, trmm_status, sort, reason,
			gone_at IS NOT NULL, device_id
		FROM trmm_expected_computers WHERE address = $1 AND trmm_agent_id = $2`, imp.Address, pc.TRMMAgentID).
		Scan(&ex.id, &ex.site, &ex.state, &ex.hostname, &ex.serial, &ex.monType, &ex.plat, &ex.goarch, &ex.osText, &ex.status, &ex.sort, &ex.reason, &ex.gone,
			&ex.device)
	found := err == nil
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return nil, err
	}
	in := sortInput{plat: pc.Platform, goarch: pc.Arch, osText: pc.OperatingSystem, hostname: pc.Hostname, serial: pc.Serial, status: pc.Status,
		duplicateSerial: serials[NormalSerial(pc.Serial)] > 1 || otherSerials[NormalSerial(pc.Serial)],
		hostTwoSites:    len(hostSites[NormalHost(pc.Hostname)]) > 1 || otherHosts[NormalHost(pc.Hostname)]}
	var already *siteDevice
	moved := found && ex.state == "moved"
	if moved {
		// Moved before: it is in EasyRMM, as the device it was matched to.
		in.already = true
		pc.DeviceID = ex.device
	} else if already = sameMachine(devs, pc.Hostname, pc.Serial); already != nil && !in.duplicateSerial {
		in.already = true
	} else {
		already = nil
	}
	pc.Sort, pc.Reason = sortComputer(in)
	state := "waiting"
	switch pc.Sort {
	case SortStays:
		state = "cannot_move"
	case SortAlready:
		state = "moved"
	}
	if found && ex.state == "moved" {
		state = "moved"
	}
	var device *uuid.UUID
	matchedBy := ""
	if already != nil {
		device, matchedBy = &already.id, "already"
		pc.DeviceID = device
	}
	var id uuid.UUID
	err = tx.QueryRow(ctx, `INSERT INTO trmm_expected_computers AS e (organization_id, site_id, import_id, address, trmm_agent_id, trmm_site_id,
			hostname, serial, monitoring_type, plat, goarch, operating_system, trmm_status, last_seen, sort, reason, state,
			device_id, matched_by, matched_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19, CASE WHEN $18::uuid IS NULL THEN NULL ELSE now() END)
		ON CONFLICT (address, trmm_agent_id) DO UPDATE SET
			organization_id = CASE WHEN e.state = 'moved' THEN e.organization_id ELSE EXCLUDED.organization_id END,
			site_id = CASE WHEN e.state = 'moved' THEN e.site_id ELSE EXCLUDED.site_id END,
			trmm_site_id = EXCLUDED.trmm_site_id, hostname = EXCLUDED.hostname, serial = EXCLUDED.serial,
			monitoring_type = EXCLUDED.monitoring_type, plat = EXCLUDED.plat, goarch = EXCLUDED.goarch,
			operating_system = EXCLUDED.operating_system, trmm_status = EXCLUDED.trmm_status, last_seen = EXCLUDED.last_seen,
			sort = EXCLUDED.sort, reason = EXCLUDED.reason,
			state = CASE WHEN e.state = 'moved' THEN 'moved' ELSE EXCLUDED.state END,
			device_id = CASE WHEN e.state = 'moved' THEN e.device_id ELSE EXCLUDED.device_id END,
			matched_by = CASE WHEN e.state = 'moved' THEN e.matched_by ELSE EXCLUDED.matched_by END,
			matched_at = CASE WHEN e.state = 'moved' THEN e.matched_at ELSE EXCLUDED.matched_at END,
			candidate_device_id = CASE WHEN EXCLUDED.state = 'moved' THEN NULL ELSE e.candidate_device_id END,
			gone_at = NULL, last_imported_at = now()
		RETURNING id`,
		org, site, imp.ID, imp.Address, pc.TRMMAgentID, cs.ID, pc.Hostname, pc.Serial, pc.MonitoringType, pc.Platform, pc.Arch,
		pc.OperatingSystem, pc.Status, pc.LastSeen, string(pc.Sort), pc.Reason, state, device, matchedBy).Scan(&id)
	if err != nil {
		return nil, err
	}
	pc.ExpectedComputerID = &id
	linkOrg, linkSite := org, site
	if found && ex.state == "moved" {
		linkSite = ex.site
		if err := tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, ex.site).Scan(&linkOrg); err != nil {
			return nil, err
		}
	}
	if err := upsertLink(ctx, tx, linkOrg, &linkSite, imp.Address, "agent", pc.TRMMAgentID, id); err != nil {
		return nil, err
	}
	if already != nil {
		if err := setRole(ctx, tx, already.id, pc.MonitoringType, userID(c)); err != nil {
			return nil, err
		}
	}
	switch {
	case !found:
		pc.Change = ChangeNew
	case ex.hostname != pc.Hostname || ex.serial != pc.Serial || ex.monType != pc.MonitoringType || ex.plat != pc.Platform ||
		ex.goarch != pc.Arch || ex.osText != pc.OperatingSystem || ex.status != pc.Status || ex.sort != string(pc.Sort) ||
		ex.reason != pc.Reason || ex.gone || (ex.state != "moved" && ex.site != site):
		pc.Change = ChangeUpdated
	default:
		pc.Change = ChangeUnchanged
	}
	return pc, nil
}
