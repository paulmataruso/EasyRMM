package trmmimport

// Where a TRMM client and its sites go (ADR-0123, section 3). Each TRMM site
// has its own destination: an earlier import's link; else the existing site
// the person chose, in any organization; else a site of the same name,
// ignoring case, or a new one, in the organization chosen for it, else in the
// client's default organization. Several TRMM sites may go to one site. The
// client's default organization is its link, else the person's choice, else
// the organization of the same name, else a new one.

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strconv"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// NewOrganization, in PlanInput.NewSiteOrganizations, makes the site in the
// organization named after its client, which is made if there is none.
const NewOrganization = "new"

// The fields a refused choice is on.
const (
	fieldOrganizations    = "organizations"
	fieldSites            = "sites"
	fieldNewOrganizations = "newSiteOrganizations"
	fieldComputers        = "computers"
)

// choices are the person's, by TRMM's IDs. In newIn, uuid.Nil is
// NewOrganization.
type choices struct {
	orgs, sites, newIn map[int64]uuid.UUID
	// computers is the site chosen for each picked computer, by agent ID.
	computers map[string]uuid.UUID
}

func parseChoices(in PlanInput) (choices, error) {
	orgs, err := parseJoins(fieldOrganizations, in.Organizations)
	if err != nil {
		return choices{}, err
	}
	sites, err := parseJoins(fieldSites, in.Sites)
	if err != nil {
		return choices{}, err
	}
	byID := map[string]string{}
	for k, v := range in.NewSiteOrganizations {
		if v == NewOrganization {
			v = uuid.Nil.String()
		} else if v == uuid.Nil.String() {
			return choices{}, apperr.Invalid(fieldNewOrganizations, fmt.Sprintf("%q is not an EasyRMM ID.", v))
		}
		byID[k] = v
	}
	newIn, err := parseJoins(fieldNewOrganizations, byID)
	if err != nil {
		return choices{}, err
	}
	for id := range newIn {
		if _, both := sites[id]; both {
			return choices{}, apperr.Invalid(fieldNewOrganizations, fmt.Sprintf(
				"TacticalRMM site %d has both an existing site and a new one chosen. Choose one.", id))
		}
	}
	return choices{orgs: orgs, sites: sites, newIn: newIn}, nil
}

// parseJoins reads {"<TRMM ID>": "<EasyRMM ID>"}. The TRMM ID is in its
// shortest form, so that no two keys name one client or site.
func parseJoins(field string, in map[string]string) (map[int64]uuid.UUID, error) {
	out := map[int64]uuid.UUID{}
	for k, v := range in {
		trmm, err := strconv.ParseInt(k, 10, 64)
		if err != nil || strconv.FormatInt(trmm, 10) != k {
			return nil, apperr.Invalid(field, fmt.Sprintf("%q is not a TacticalRMM ID.", k))
		}
		id, err := uuid.Parse(v)
		if err != nil {
			return nil, apperr.Invalid(field, fmt.Sprintf("%q is not an EasyRMM ID.", v))
		}
		out[trmm] = id
	}
	return out, nil
}

// parseDestinations reads the site chosen for each picked computer. A choice
// for any other computer, also one of a whole site, is refused.
func parseDestinations(in map[string]string, picked []string) (map[string]uuid.UUID, error) {
	out := map[string]uuid.UUID{}
	for agent, v := range in {
		if !ValidAgentID(agent) || !slices.Contains(picked, agent) {
			return nil, apperr.Invalid(fieldComputers, fmt.Sprintf("%q is not a computer picked for this import.", agent))
		}
		id, err := uuid.Parse(v)
		if err != nil {
			return nil, apperr.Invalid(fieldComputers, fmt.Sprintf("%q is not an EasyRMM ID.", v))
		}
		out[agent] = id
	}
	return out, nil
}

// within refuses a choice for a client or site that is not of the import's
// chosen sites.
func (ch choices) within(sites []ChosenSite) error {
	clients, ids := map[int64]bool{}, map[int64]bool{}
	for _, cs := range sites {
		clients[cs.ClientID], ids[cs.ID] = true, true
	}
	for id := range ch.orgs {
		if !clients[id] {
			return apperr.Invalid(fieldOrganizations, fmt.Sprintf("TacticalRMM client %d has no site chosen for this import.", id))
		}
	}
	for field, m := range map[string]map[int64]uuid.UUID{fieldSites: ch.sites, fieldNewOrganizations: ch.newIn} {
		for id := range m {
			if !ids[id] {
				return apperr.Invalid(field, fmt.Sprintf("TacticalRMM site %d is not chosen for this import.", id))
			}
		}
	}
	return nil
}

// match is the organization or site found; id is uuid.Nil for one to make.
type match struct {
	id uuid.UUID
	// org and orgName are a site's organization; org is uuid.Nil for one to
	// make.
	org     uuid.UUID
	orgName string
	name    string
	action  string
	chosen  bool
}

// findOrg finds the organization a TRMM client is.
func (s *Service) findOrg(ctx context.Context, tx pgx.Tx, address string, cs ChosenSite, ch choices) (match, error) {
	pick, picked := ch.orgs[cs.ClientID]
	m := match{action: ActionLinked}
	err := tx.QueryRow(ctx, `SELECT o.id, o.name FROM trmm_links l JOIN organizations o ON o.id = l.easyrmm_id
		WHERE l.address = $1 AND l.kind = 'client' AND l.trmm_id = $2`, address, strconv.FormatInt(cs.ClientID, 10)).Scan(&m.id, &m.name)
	if err == nil {
		if picked && pick != m.id {
			return match{}, apperr.Invalid(fieldOrganizations, fmt.Sprintf(
				"TacticalRMM client %q is already linked to the organization %q by an earlier import. An import does not change a link.", cs.ClientName, m.name))
		}
		return m, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return match{}, err
	}
	if picked {
		m = match{id: pick, action: ActionJoin, chosen: true}
		err = tx.QueryRow(ctx, `SELECT name FROM organizations WHERE id = $1`, pick).Scan(&m.name)
		if errors.Is(err, pgx.ErrNoRows) {
			return match{}, apperr.Invalid(fieldOrganizations, fmt.Sprintf(
				"The organization chosen for TacticalRMM client %q is not in EasyRMM. Choose another.", cs.ClientName))
		}
		return m, err
	}
	id, name, err := orgByName(ctx, tx, orgName(cs))
	if err != nil || id != uuid.Nil {
		return match{id: id, name: name, action: ActionJoin}, err
	}
	return match{name: orgName(cs), action: ActionCreate}, nil
}

// orgByName finds an organization ignoring case; uuid.Nil is none.
func orgByName(ctx context.Context, tx pgx.Tx, name string) (uuid.UUID, string, error) {
	var id uuid.UUID
	var found string
	err := tx.QueryRow(ctx, `SELECT id, name FROM organizations WHERE lower(name) = lower($1)`, name).Scan(&id, &found)
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, name, nil
	}
	return id, found, err
}

// findSite finds where a TRMM site goes, def being its client's default
// organization.
func (s *Service) findSite(ctx context.Context, tx pgx.Tx, address string, cs ChosenSite, def match, ch choices) (match, error) {
	pick, picked := ch.sites[cs.ID]
	in, newSite := ch.newIn[cs.ID]
	m := match{action: ActionLinked}
	err := tx.QueryRow(ctx, `SELECT s.id, s.name, o.id, o.name FROM trmm_links l JOIN sites s ON s.id = l.easyrmm_id
		JOIN organizations o ON o.id = s.organization_id
		WHERE l.address = $1 AND l.kind = 'site' AND l.trmm_id = $2`, address, strconv.FormatInt(cs.ID, 10)).Scan(&m.id, &m.name, &m.org, &m.orgName)
	if err == nil {
		field := ""
		if picked && pick != m.id {
			field = fieldSites
		} else if newSite {
			field = fieldNewOrganizations
		}
		if field != "" {
			return match{}, apperr.Invalid(field, fmt.Sprintf(
				"TacticalRMM site %q is already linked to the site %q by an earlier import. An import does not change a link.", cs.Name, m.name))
		}
		return m, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return match{}, err
	}
	if picked {
		m = match{id: pick, action: ActionJoin, chosen: true}
		err = tx.QueryRow(ctx, `SELECT s.name, o.id, o.name FROM sites s JOIN organizations o ON o.id = s.organization_id
			WHERE s.id = $1 AND s.kind = 'normal'`, pick).Scan(&m.name, &m.org, &m.orgName)
		if errors.Is(err, pgx.ErrNoRows) {
			return match{}, apperr.Invalid(fieldSites, fmt.Sprintf(
				"The site chosen for TacticalRMM site %q is not in EasyRMM. Choose another.", cs.Name))
		}
		return m, err
	}
	m = match{org: def.id, orgName: def.name, action: ActionCreate}
	switch {
	case newSite && in != uuid.Nil:
		m.org = in
		err = tx.QueryRow(ctx, `SELECT name FROM organizations WHERE id = $1`, in).Scan(&m.orgName)
		if errors.Is(err, pgx.ErrNoRows) {
			return match{}, apperr.Invalid(fieldNewOrganizations, fmt.Sprintf(
				"The organization chosen for TacticalRMM site %q is not in EasyRMM. Choose another.", cs.Name))
		}
		if err != nil {
			return match{}, err
		}
	case newSite || def.id == uuid.Nil:
		// The organization named after the client, which another site may
		// have made a moment ago.
		if m.org, m.orgName, err = orgByName(ctx, tx, orgName(cs)); err != nil {
			return match{}, err
		}
	}
	if m.org == uuid.Nil {
		return m, nil
	}
	// A site name is one of its organization: a new site of a name it has
	// joins that site, and the preview says so.
	err = tx.QueryRow(ctx, `SELECT id FROM sites WHERE organization_id = $1 AND lower(name) = lower($2)`, m.org, siteName(cs)).Scan(&m.id)
	if errors.Is(err, pgx.ErrNoRows) {
		return m, nil
	}
	m.action = ActionJoin
	return m, err
}
