package trmmimport

import (
	"context"
	"encoding/json"
	"fmt"
	"maps"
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
)

// ConnectInput is the address of TRMM's API and, for a certificate this
// server does not trust, the SHA-256 the person pinned.
type ConnectInput struct {
	Address           string `json:"address"`
	CertificateSHA256 string `json:"certificateSha256"`
}

// VisibleSite is a site the key sees, with its number of computers.
type VisibleSite struct {
	ID        int64  `json:"id"`
	Name      string `json:"name"`
	Computers int    `json:"computers"`
	// Chosen says it is in the import's allow-list.
	Chosen bool `json:"chosen"`
}

// VisibleClient is a client the key sees, with its sites.
type VisibleClient struct {
	ID        int64         `json:"id"`
	Name      string        `json:"name"`
	Computers int           `json:"computers"`
	Sites     []VisibleSite `json:"sites"`
}

// Visible is everything the key sees, and the warning to read with it.
type Visible struct {
	Clients       []VisibleClient `json:"clients"`
	ClientCount   int             `json:"clientCount"`
	SiteCount     int             `json:"siteCount"`
	ComputerCount int             `json:"computerCount"`
	Notice        string          `json:"notice"`
}

// Connected is Connect's answer: the import it began and what the key sees.
type Connected struct {
	Import  *Import  `json:"import"`
	Visible *Visible `json:"visible"`
}

func plural(n int, one, many string) string {
	if n == 1 {
		return "1 " + one
	}
	return strconv.Itoa(n) + " " + many
}

// sites are the sites seen, by ID, as an import would keep them.
func (v *Visible) sites() map[int64]ChosenSite {
	out := map[int64]ChosenSite{}
	for _, vc := range v.Clients {
		for _, vs := range vc.Sites {
			out[vs.ID] = ChosenSite{ID: vs.ID, Name: vs.Name, ClientID: vc.ID, ClientName: vc.Name}
		}
	}
	return out
}

// visible reads the clients and sites the key sees (GET /clients/ and GET
// /clients/sites/, together: a site the one answer lacks is taken from the
// other).
func visible(ctx context.Context, cl *Client, chosen []ChosenSite) (*Visible, error) {
	clients, err := cl.Clients(ctx)
	if err != nil {
		return nil, err
	}
	sites, err := cl.Sites(ctx)
	if err != nil {
		return nil, err
	}
	isChosen := map[int64]bool{}
	for _, c := range chosen {
		isChosen[c.ID] = true
	}
	byID := map[int64]*VisibleClient{}
	seenSite := map[int64]bool{}
	add := func(clientID int64, clientName string) *VisibleClient {
		vc := byID[clientID]
		if vc == nil {
			vc = &VisibleClient{ID: clientID, Name: cleanText(clientName, 200), Sites: []VisibleSite{}}
			byID[clientID] = vc
		}
		return vc
	}
	addSite := func(vc *VisibleClient, st TRMMSite) {
		id := int64(st.ID)
		if id <= 0 || seenSite[id] {
			return
		}
		seenSite[id] = true
		n := max(int(st.AgentCount), 0)
		vc.Sites = append(vc.Sites, VisibleSite{ID: id, Name: cleanText(string(st.Name), 200), Computers: n, Chosen: isChosen[id]})
		vc.Computers += n
	}
	for _, c := range clients {
		if c.ID <= 0 {
			continue
		}
		vc := add(int64(c.ID), string(c.Name))
		for _, st := range c.Sites {
			addSite(vc, st)
		}
	}
	for _, st := range sites {
		if st.ClientID <= 0 {
			continue
		}
		addSite(add(int64(st.ClientID), string(st.ClientName)), st)
	}
	v := &Visible{Clients: []VisibleClient{}}
	for _, vc := range byID {
		sort.Slice(vc.Sites, func(i, j int) bool { return strings.ToLower(vc.Sites[i].Name) < strings.ToLower(vc.Sites[j].Name) })
		v.Clients = append(v.Clients, *vc)
		v.SiteCount += len(vc.Sites)
		v.ComputerCount += vc.Computers
	}
	sort.Slice(v.Clients, func(i, j int) bool { return strings.ToLower(v.Clients[i].Name) < strings.ToLower(v.Clients[j].Name) })
	v.ClientCount = len(v.Clients)
	v.Notice = fmt.Sprintf("This key can see %s and %s. If that is more than you allowed, stop and fix the role in TRMM: "+
		"a role with no allowed clients or sites sees everything.", plural(v.ClientCount, "client", "clients"), plural(v.SiteCount, "site", "sites"))
	return v, nil
}

// Connect checks the address and the key against TRMM (its version must be
// 1.0 or later) and begins an import: one run of the wizard. It answers what
// the key sees. The key is used for this request only.
func (s *Service) Connect(ctx context.Context, c access.Caller, in ConnectInput, key string) (*Connected, error) {
	if err := requireSuper(c); err != nil {
		return nil, err
	}
	address, err := ParseAddress(in.Address)
	if err != nil {
		return nil, err
	}
	pin, err := ParseFingerprint(in.CertificateSHA256)
	if err != nil {
		return nil, err
	}
	cl, err := s.client(address, pin, key)
	if err != nil {
		return nil, err
	}
	fail := func(err error) error {
		code := "error"
		if ae, ok := apperr.As(err); ok {
			code = ae.Code
		}
		_ = s.audit.Record(ctx, audit.Event{Actor: c.Actor, Action: ActionConnect, Outcome: audit.Failure, TargetType: "trmm",
			TargetID: address, Details: map[string]any{"address": address, "error": code}})
		return err
	}
	di, err := cl.DashInfo(ctx)
	if err != nil {
		return nil, fail(err)
	}
	version := cleanText(string(di.Version), 40)
	if err := CheckVersion(version); err != nil {
		return nil, fail(err)
	}
	vis, err := visible(ctx, cl, nil)
	if err != nil {
		return nil, fail(err)
	}
	seen, _ := json.Marshal(SeenCounts{Clients: vis.ClientCount, Sites: vis.SiteCount, Computers: vis.ComputerCount})
	var id uuid.UUID
	var imp *Import
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var by *uuid.UUID
		if c.Principal != nil {
			by = &c.Principal.UserID
		}
		if err := tx.QueryRow(ctx, `INSERT INTO trmm_imports (address, certificate_sha256, trmm_version, created_by, created_by_label, seen)
			VALUES ($1, $2, $3, $4, $5, $6) RETURNING id`, address, pin, version, by, c.Actor.Label, seen).Scan(&id); err != nil {
			return err
		}
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionConnect, Outcome: audit.Success, TargetType: "trmm_import",
			TargetID: id.String(), Details: map[string]any{"address": address, "version": version, "clients": vis.ClientCount,
				"sites": vis.SiteCount, "computers": vis.ComputerCount, "certificatePinned": pin != ""}}); err != nil {
			return err
		}
		imp, err = s.loadImport(ctx, tx, id)
		return err
	})
	if err != nil {
		return nil, err
	}
	return &Connected{Import: imp, Visible: vis}, nil
}

// Visible answers what the key sees now, marking the import's chosen sites.
func (s *Service) Visible(ctx context.Context, c access.Caller, id uuid.UUID, key string) (*Visible, error) {
	imp, err := s.GetImport(ctx, c, id)
	if err != nil {
		return nil, err
	}
	cl, err := s.client(imp.Address, imp.pin, key)
	if err != nil {
		return nil, err
	}
	return visible(ctx, cl, imp.Sites)
}

// SiteChoice is what was ticked: whole TRMM sites by ID, and single computers
// by their TRMM site's ID and their agent IDs.
type SiteChoice struct {
	SiteIDs   []int64             `json:"siteIds"`
	Computers map[string][]string `json:"computers"`
}

// picks reads the computers ticked, by TRMM site ID, sorted and each once. A
// site with none is dropped.
func (in SiteChoice) picks() (map[int64][]string, error) {
	out := map[int64][]string{}
	total := 0
	for k, agents := range in.Computers {
		sid, err := strconv.ParseInt(k, 10, 64)
		if err != nil || strconv.FormatInt(sid, 10) != k {
			return nil, apperr.Invalid(fieldComputers, fmt.Sprintf("%q is not a TacticalRMM ID.", k))
		}
		for _, a := range agents {
			if !ValidAgentID(a) {
				return nil, apperr.Invalid(fieldComputers, fmt.Sprintf("%q is not a TacticalRMM agent ID.", a))
			}
		}
		if len(agents) == 0 {
			continue
		}
		list := slices.Clone(agents)
		slices.Sort(list)
		out[sid] = slices.Compact(list)
		total += len(out[sid])
	}
	if total > MaxComputers {
		return nil, apperr.Invalid(fieldComputers, fmt.Sprintf(
			"Pick at most %d single computers for one import. Tick whole sites for more.", MaxComputers))
	}
	return out, nil
}

// ChooseSites keeps what was ticked as the import's allow-list: every later
// answer of TRMM is filtered by it, whatever the key could see. Each site must
// be one the key sees now, and each computer one TRMM has in its site now, or
// one picked there before: that one stays, so an import can say it is gone.
func (s *Service) ChooseSites(ctx context.Context, c access.Caller, id uuid.UUID, in SiteChoice, key string) (*Import, error) {
	imp, err := s.GetImport(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if imp.ActiveRunID != nil {
		return nil, apperr.Conflict("trmm_move_running", "Computers are being moved for this import. Wait for the run to end, or stop it, before you change its sites.")
	}
	picks, err := in.picks()
	if err != nil {
		return nil, err
	}
	if len(in.SiteIDs) == 0 && len(picks) == 0 {
		return nil, apperr.Invalid("siteIds", "Tick at least one site or computer.")
	}
	if len(in.SiteIDs)+len(picks) > MaxSites {
		return nil, apperr.Invalid("siteIds", fmt.Sprintf("Choose at most %d sites for one import.", MaxSites))
	}
	cl, err := s.client(imp.Address, imp.pin, key)
	if err != nil {
		return nil, err
	}
	vis, err := visible(ctx, cl, nil)
	if err != nil {
		return nil, err
	}
	known := vis.sites()
	chosen := []ChosenSite{}
	dup := map[int64]bool{}
	for _, sid := range in.SiteIDs {
		cs, ok := known[sid]
		if !ok {
			return nil, apperr.Invalid("siteIds", fmt.Sprintf("TacticalRMM site %d is not one this key sees.", sid))
		}
		if !dup[sid] {
			dup[sid] = true
			chosen = append(chosen, cs)
		}
	}
	for _, sid := range slices.Sorted(maps.Keys(picks)) {
		cs, ok := known[sid]
		if !ok {
			return nil, apperr.Invalid(fieldComputers, fmt.Sprintf("TacticalRMM site %d is not one this key sees.", sid))
		}
		if dup[sid] {
			return nil, apperr.Invalid(fieldComputers, fmt.Sprintf("TacticalRMM site %q is ticked whole and by computer. Choose one.", cs.Name))
		}
		list, err := cl.SiteAgents(ctx, sid)
		if err != nil {
			return nil, err
		}
		has := map[string]bool{}
		for _, a := range list {
			has[string(a.AgentID)] = true
		}
		for _, was := range imp.Sites {
			if was.ID == sid {
				for _, a := range was.Agents {
					has[a] = true
				}
			}
		}
		for _, a := range picks[sid] {
			if !has[a] {
				return nil, apperr.Invalid(fieldComputers, fmt.Sprintf("%q is not a computer of TacticalRMM site %q now.", a, cs.Name))
			}
		}
		cs.Agents = picks[sid]
		chosen = append(chosen, cs)
	}
	sort.Slice(chosen, func(i, j int) bool {
		if chosen[i].ClientName != chosen[j].ClientName {
			return strings.ToLower(chosen[i].ClientName) < strings.ToLower(chosen[j].ClientName)
		}
		return strings.ToLower(chosen[i].Name) < strings.ToLower(chosen[j].Name)
	})
	b, _ := json.Marshal(chosen)
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE trmm_imports SET sites = $2, sites_chosen_at = $3 WHERE id = $1`, id, b, s.now()); err != nil {
			return err
		}
		imp, err = s.loadImport(ctx, tx, id)
		return err
	})
	return imp, err
}

// SiteComputer is a computer of a TRMM site, as it is picked from.
type SiteComputer struct {
	AgentID         string     `json:"agentId"`
	Hostname        string     `json:"hostname"`
	OperatingSystem string     `json:"operatingSystem"`
	Platform        string     `json:"platform"`
	Status          string     `json:"status"`
	LastSeen        *time.Time `json:"lastSeen"`
	MonitoringType  string     `json:"monitoringType"`
}

// SiteComputers answers the computers of one TRMM site the key sees now, by
// host name, for the person to pick from.
func (s *Service) SiteComputers(ctx context.Context, c access.Caller, id uuid.UUID, siteID int64, key string) ([]SiteComputer, error) {
	imp, err := s.GetImport(ctx, c, id)
	if err != nil {
		return nil, err
	}
	cl, err := s.client(imp.Address, imp.pin, key)
	if err != nil {
		return nil, err
	}
	vis, err := visible(ctx, cl, nil)
	if err != nil {
		return nil, err
	}
	if _, ok := vis.sites()[siteID]; !ok {
		return nil, apperr.Invalid("siteId", fmt.Sprintf("TacticalRMM site %d is not one this key sees.", siteID))
	}
	list, err := cl.SiteAgents(ctx, siteID)
	if err != nil {
		return nil, err
	}
	out := []SiteComputer{}
	for _, a := range list {
		if !ValidAgentID(string(a.AgentID)) {
			continue
		}
		pc := computerOf(a)
		out = append(out, SiteComputer{AgentID: pc.TRMMAgentID, Hostname: pc.Hostname, OperatingSystem: pc.OperatingSystem,
			Platform: pc.Platform, Status: pc.Status, LastSeen: pc.LastSeen, MonitoringType: pc.MonitoringType})
	}
	sort.SliceStable(out, func(i, j int) bool { return strings.ToLower(out[i].Hostname) < strings.ToLower(out[j].Hostname) })
	return out, nil
}
