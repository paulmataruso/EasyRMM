package grouppolicy

import (
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"sort"
	"strings"
	"sync"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/admx"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// resultData is the data of the result line a script's output ends with.
func resultData(stdout string) (json.RawMessage, error) {
	lines := strings.Split(strings.TrimRight(stdout, "\r\n \t"), "\n")
	body, ok := strings.CutPrefix(strings.TrimSpace(lines[len(lines)-1]), winmod.ResultPrefix)
	if !ok {
		return nil, errors.New("no result line")
	}
	var env struct {
		Data json.RawMessage `json:"data"`
	}
	if err := json.Unmarshal([]byte(body), &env); err != nil {
		return nil, err
	}
	return env.Data, nil
}

func isTemplatePath(p string) bool { return templateRe.MatchString(p) }

// ingestManifest keeps a page of the controller's file listing. The first page (offset 0) starts a new listing.
func (s *Service) ingestManifest(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	raw, err := resultData(ev.Stdout)
	if err != nil {
		return nil //nolint:nilerr // a result that cannot be read is not ingested; the job still ends
	}
	m, err := strict[AdmxManifest](raw)
	if err != nil {
		return nil //nolint:nilerr // a result that cannot be read is not ingested; the job still ends
	}
	if m.Offset == 0 {
		if _, err := tx.Exec(ctx, `DELETE FROM gpo_admx_manifest WHERE device_id = $1`, ev.DeviceID); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM gpo_admx_partial WHERE device_id = $1`, ev.DeviceID); err != nil {
			return err
		}
		langs := m.Languages
		if langs == nil {
			langs = []string{}
		}
		if _, err := tx.Exec(ctx, `INSERT INTO gpo_admx_syncs (device_id, organization_id, source, lang, languages, lang_found, total, updated_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, now())
			ON CONFLICT (device_id) DO UPDATE SET organization_id = $2, source = $3, lang = $4, languages = $5, lang_found = $6, total = $7, updated_at = now()`,
			ev.DeviceID, ev.OrgID, m.Source, m.Lang, langs, m.LangFound, m.Total); err != nil {
			return err
		}
	}
	for _, f := range m.Files {
		if !isTemplatePath(f.Path) || !sha256Hex.MatchString(f.SHA256) || f.Size < 0 || f.Size > MaxTemplateBytes {
			continue
		}
		if _, err := tx.Exec(ctx, `INSERT INTO gpo_admx_manifest (device_id, organization_id, path, sha256, size_bytes) VALUES ($1, $2, $3, $4, $5)
			ON CONFLICT (device_id, path) DO UPDATE SET sha256 = $4, size_bytes = $5`, ev.DeviceID, ev.OrgID, f.Path, f.SHA256, f.Size); err != nil {
			return err
		}
	}
	return nil
}

// ingestFetch keeps the files a fetch carried. A file is stored once all of it has arrived, unzipped, and only if its hash is the
// one the controller said (the content, not the claim, is what is stored by hash).
func (s *Service) ingestFetch(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	raw, err := resultData(ev.Stdout)
	if err != nil {
		return nil //nolint:nilerr // a result that cannot be read is not ingested; the job still ends
	}
	f, err := strict[AdmxFetched](raw)
	if err != nil {
		return nil //nolint:nilerr // a result that cannot be read is not ingested; the job still ends
	}
	for _, part := range f.Files {
		if !isTemplatePath(part.Path) {
			continue
		}
		if part.Missing {
			if _, err := tx.Exec(ctx, `DELETE FROM gpo_admx_manifest WHERE device_id = $1 AND path = $2`, ev.DeviceID, part.Path); err != nil {
				return err
			}
			continue
		}
		if !sha256Hex.MatchString(part.SHA256) || part.Total < 1 || part.Total > 6_000_000 || part.Offset < 0 || part.Size < 0 || part.Size > MaxTemplateBytes {
			continue
		}
		if len(part.Part) == 0 || len(part.Part) > FetchBudget+64 || !b64Chunk.MatchString(part.Part) {
			continue
		}
		whole := part.Part
		if part.Offset > 0 || part.Offset+len(part.Part) < part.Total {
			var have string
			var total int
			var sum string
			err := tx.QueryRow(ctx, `SELECT got, total, sha256 FROM gpo_admx_partial WHERE device_id = $1 AND path = $2`, ev.DeviceID, part.Path).Scan(&have, &total, &sum)
			switch {
			case part.Offset == 0:
				have = ""
			case errors.Is(err, pgx.ErrNoRows) || err != nil:
				continue
			case len(have) != part.Offset || total != part.Total || sum != part.SHA256:
				continue
			}
			whole = have + part.Part
			if len(whole) < part.Total {
				if _, err := tx.Exec(ctx, `INSERT INTO gpo_admx_partial (device_id, path, sha256, total, got, updated_at) VALUES ($1, $2, $3, $4, $5, now())
					ON CONFLICT (device_id, path) DO UPDATE SET sha256 = $3, total = $4, got = $5, updated_at = now()`, ev.DeviceID, part.Path, part.SHA256, part.Total, whole); err != nil {
					return err
				}
				continue
			}
		}
		if len(whole) != part.Total {
			continue
		}
		if _, err := tx.Exec(ctx, `DELETE FROM gpo_admx_partial WHERE device_id = $1 AND path = $2`, ev.DeviceID, part.Path); err != nil {
			return err
		}
		gz, err := base64.StdEncoding.DecodeString(whole)
		if err != nil {
			continue
		}
		content, err := gunzipLimited(gz, MaxTemplateBytes)
		if err != nil {
			continue
		}
		sum := sha256.Sum256(content)
		if hex.EncodeToString(sum[:]) != part.SHA256 {
			continue
		}
		if _, err := tx.Exec(ctx, `INSERT INTO gpo_admx_files (organization_id, sha256, size_bytes, gz) VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING`,
			ev.OrgID, part.SHA256, len(content), gz); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE gpo_admx_manifest SET sha256 = $3, size_bytes = $4 WHERE device_id = $1 AND path = $2`, ev.DeviceID, part.Path, part.SHA256, len(content)); err != nil {
			return err
		}
	}
	return nil
}

func gunzipLimited(gz []byte, limit int64) ([]byte, error) {
	r, err := gzip.NewReader(bytes.NewReader(gz))
	if err != nil {
		return nil, err
	}
	defer func() { _ = r.Close() }()
	out, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(out)) > limit {
		return nil, errors.New("too large")
	}
	return out, nil
}

// AdmxNext is what the console should ask the controller for next.
type AdmxNext struct {
	Paths  string `json:"paths"`
	Offset int    `json:"offset"`
}

// AdmxStatus says how far the copy of the controller's templates has got.
type AdmxStatus struct {
	Source    string   `json:"source"`
	Lang      string   `json:"lang"`
	Languages []string `json:"languages"`
	LangFound bool     `json:"langFound"`
	Total     int      `json:"total"`
	Listed    int      `json:"listed"`
	Stored    int      `json:"stored"`
	// ListNext is the offset of the next listing page while the listing is incomplete.
	ListNext *int      `json:"listNext"`
	Next     *AdmxNext `json:"next"`
	Ready    bool      `json:"ready"`
	Hash     string    `json:"hash"`
}

// AdmxStatus reads the sync state. It needs gpo.view.
func (s *Service) AdmxStatus(ctx context.Context, c access.Caller, device uuid.UUID) (*AdmxStatus, error) {
	var out *AdmxStatus
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		org, _, err := s.anyWindowsFor(ctx, tx, c, device, rbac.PermGPOView)
		if err != nil {
			return err
		}
		out, err = admxStatusIn(ctx, tx, org, device)
		return err
	})
	return out, wrap(err, "reading the template sync")
}

func admxStatusIn(ctx context.Context, tx pgx.Tx, org, device uuid.UUID) (*AdmxStatus, error) {
	st := &AdmxStatus{Languages: []string{}}
	err := tx.QueryRow(ctx, `SELECT source, lang, languages, lang_found, total FROM gpo_admx_syncs WHERE device_id = $1 AND organization_id = $2`, device, org).
		Scan(&st.Source, &st.Lang, &st.Languages, &st.LangFound, &st.Total)
	if errors.Is(err, pgx.ErrNoRows) {
		return st, nil
	}
	if err != nil {
		return nil, err
	}
	rows, err := tx.Query(ctx, `SELECT m.path, m.sha256, (f.sha256 IS NOT NULL) AS stored,
			coalesce((SELECT length(q.got) FROM gpo_admx_partial q WHERE q.device_id = m.device_id AND q.path = m.path), 0)
		FROM gpo_admx_manifest m LEFT JOIN gpo_admx_files f ON f.organization_id = m.organization_id AND f.sha256 = m.sha256
		WHERE m.device_id = $1 ORDER BY m.path`, device)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	h := sha256.New()
	var missing []string
	firstOffset := 0
	for rows.Next() {
		var path, sum string
		var stored bool
		var have int
		if err := rows.Scan(&path, &sum, &stored, &have); err != nil {
			return nil, err
		}
		st.Listed++
		h.Write([]byte(path + ":" + sum + "\n"))
		if stored {
			st.Stored++
			continue
		}
		if len(missing) == 0 {
			firstOffset = have
		}
		if len(missing) < MaxFetchPaths && len(strings.Join(append(missing, path), "|")) <= 4200 {
			missing = append(missing, path)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	switch {
	case st.Listed < st.Total:
		n := st.Listed
		st.ListNext = &n
	case len(missing) > 0:
		st.Next = &AdmxNext{Paths: strings.Join(missing, "|"), Offset: firstOffset}
	case st.Total > 0 && st.Stored == st.Listed && st.Listed > 0:
		st.Ready = true
		st.Hash = hex.EncodeToString(h.Sum(nil))
	}
	return st, nil
}

// maxCached bounds the parsed catalogs the service keeps.
const maxCached = 6

type catCache struct {
	mu sync.Mutex
	m  map[string]*admx.Catalog
}

func (cc *catCache) get(key string) *admx.Catalog {
	cc.mu.Lock()
	defer cc.mu.Unlock()
	return cc.m[key]
}

func (cc *catCache) put(key string, c *admx.Catalog) {
	cc.mu.Lock()
	defer cc.mu.Unlock()
	if cc.m == nil {
		cc.m = map[string]*admx.Catalog{}
	}
	if len(cc.m) >= maxCached {
		for k := range cc.m {
			delete(cc.m, k)
			break
		}
	}
	cc.m[key] = c
}

// Catalog returns the parsed catalog of the controller's templates. It is built from the stored files when their hash is not
// the one cached, so a template added to the central store shows up after the next sync with no release of ours.
func (s *Service) Catalog(ctx context.Context, c access.Caller, device uuid.UUID) (*admx.Catalog, *AdmxStatus, error) {
	var (
		cat *admx.Catalog
		st  *AdmxStatus
	)
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		org, _, err := s.anyWindowsFor(ctx, tx, c, device, rbac.PermGPOView)
		if err != nil {
			return err
		}
		if st, err = admxStatusIn(ctx, tx, org, device); err != nil {
			return err
		}
		if !st.Ready {
			return apperr.Conflict("templates_not_loaded", "The administrative templates have not been loaded from this controller yet.")
		}
		key := org.String() + ":" + st.Lang + ":" + st.Hash
		if cat = s.cache.get(key); cat != nil {
			return nil
		}
		rows, err := tx.Query(ctx, `SELECT m.path, f.gz FROM gpo_admx_manifest m JOIN gpo_admx_files f ON f.organization_id = m.organization_id AND f.sha256 = m.sha256 WHERE m.device_id = $1`, device)
		if err != nil {
			return err
		}
		defer rows.Close()
		src := admx.Source{Lang: st.Lang, Hash: st.Hash, ADMX: map[string][]byte{}, ADML: map[string][]byte{}}
		for rows.Next() {
			var path string
			var gz []byte
			if err := rows.Scan(&path, &gz); err != nil {
				return err
			}
			b, err := gunzipLimited(gz, MaxTemplateBytes)
			if err != nil {
				continue
			}
			if strings.HasSuffix(strings.ToLower(path), ".admx") {
				src.ADMX[path] = b
			} else if _, name, ok := strings.Cut(path, "/"); ok {
				src.ADML[name] = b
			}
		}
		if err := rows.Err(); err != nil {
			return err
		}
		cat = admx.Build(src)
		s.cache.put(key, cat)
		return nil
	})
	return cat, st, wrap(err, "reading the templates")
}

// PolSet is a GPO's registry policy as read: the entries of both hives, with the versions the GPO had.
type PolSet struct {
	Computer []admx.PolEntry
	User     []admx.PolEntry
	Versions Versions
	TooLarge bool
}

func parsePolFile(f PolFile) ([]admx.PolEntry, error) {
	if !f.Present || f.GZ == "" {
		return nil, nil
	}
	gz, err := base64.StdEncoding.DecodeString(f.GZ)
	if err != nil {
		return nil, err
	}
	b, err := gunzipLimited(gz, 16<<20)
	if err != nil {
		return nil, err
	}
	return admx.ParsePol(b)
}

// LocalGPO is the name the template pages use for "the computer's own policy" where they take a GPO's identifier.
const LocalGPO = "local"

// PolOf reads the entries of the GPO's last pol_read result (the console reads the GPO before it edits it).
func (s *Service) PolOf(ctx context.Context, c access.Caller, device uuid.UUID, gpo string) (*PolSet, error) {
	var set *PolSet
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if gpo == LocalGPO {
			if _, _, err := s.anyWindowsFor(ctx, tx, c, device, rbac.PermGPOView); err != nil {
				return err
			}
			var err error
			set, err = polInLocal(ctx, tx, device)
			return err
		}
		if _, _, err := s.deviceFor(ctx, tx, c, device, rbac.PermGPOView); err != nil {
			return err
		}
		var err error
		set, err = polIn(ctx, tx, device, gpo)
		return err
	})
	return set, wrap(err, "reading a registry policy")
}

func polIn(ctx context.Context, tx pgx.Tx, device uuid.UUID, gpo string) (*PolSet, error) {
	raw, err := json.Marshal(map[string]string{"id": gpo})
	if err != nil {
		return nil, err
	}
	key, err := winmod.ParamsKey(raw)
	if err != nil {
		return nil, err
	}
	var data []byte
	if err := tx.QueryRow(ctx, `SELECT data FROM windows_module_snapshots WHERE device_id = $1 AND action = 'group_policy.pol_read' AND params_hash = $2`, device, key).Scan(&data); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, apperr.Conflict("not_read", "Read this GPO's registry policy first.")
		}
		return nil, err
	}
	var pr PolRead
	if err := json.Unmarshal(data, &pr); err != nil {
		return nil, err
	}
	set := &PolSet{Versions: pr.Versions, TooLarge: pr.Computer.TooLarge || pr.User.TooLarge}
	if set.Computer, err = parsePolFile(pr.Computer); err != nil {
		return nil, apperr.Conflict("bad_policy_file", "The GPO's computer registry policy file could not be read.")
	}
	if set.User, err = parsePolFile(pr.User); err != nil {
		return nil, apperr.Conflict("bad_policy_file", "The GPO's user registry policy file could not be read.")
	}
	return set, nil
}

// TreeNode is a category of the template tree with the number of settings in it and below it.
type TreeNode struct {
	ID      string `json:"id"`
	Display string `json:"display"`
	Parent  string `json:"parent"`
	Direct  int    `json:"direct"`
	Total   int    `json:"total"`
}

// Tree lists the categories, parents before children.
func Tree(c *admx.Catalog) []TreeNode {
	out := []TreeNode{}
	var walk func(id string, depth int) int
	idx := map[string]int{}
	walk = func(id string, depth int) int {
		cat := c.Categories[id]
		if cat == nil {
			return 0
		}
		i := len(out)
		out = append(out, TreeNode{ID: id, Display: cat.Display, Parent: cat.Parent, Direct: len(c.In(id))})
		idx[id] = i
		total := len(c.In(id))
		if depth < 12 {
			for _, ch := range cat.Children {
				total += walk(ch, depth+1)
			}
		}
		out[i].Total = total
		return total
	}
	for _, r := range c.Roots {
		walk(r, 0)
	}
	return out
}

// PolicyRow is a setting in a list.
type PolicyRow struct {
	ID       string `json:"id"`
	Display  string `json:"display"`
	Class    string `json:"class"`
	Category string `json:"category"`
	State    string `json:"state,omitempty"`
}

// PolicyList is a page of settings.
type PolicyList struct {
	Total int         `json:"total"`
	Items []PolicyRow `json:"items"`
}

// ListPolicies lists settings in a category, or matching a search, optionally with their state in a GPO's registry policy.
func ListPolicies(c *admx.Catalog, q, category, class string, set *PolSet, scope string, configuredOnly bool, offset, limit int) PolicyList {
	var all []*admx.Policy
	switch {
	case strings.TrimSpace(q) != "":
		for _, h := range c.Search(q, class, 2000) {
			all = append(all, h.Policy)
		}
	case category != "":
		all = c.In(category)
	default:
		all = c.Policies
	}
	state := func(p *admx.Policy) string {
		if set == nil {
			return ""
		}
		sc := scope
		switch p.Class {
		case "Machine":
			sc = admx.ScopeComputer
		case "User":
			sc = admx.ScopeUser
		}
		ents := set.Computer
		if sc == admx.ScopeUser {
			ents = set.User
		}
		return p.StateOf(ents).State
	}
	rows := []PolicyRow{}
	for _, p := range all {
		if class != "" && p.Class != class && p.Class != "Both" {
			continue
		}
		st := state(p)
		if configuredOnly && (st == "" || st == "notConfigured") {
			continue
		}
		rows = append(rows, PolicyRow{ID: p.ID, Display: p.Display, Class: p.Class, Category: c.Path(p.Category), State: st})
	}
	total := len(rows)
	if offset > len(rows) {
		offset = len(rows)
	}
	rows = rows[offset:min(len(rows), offset+limit)]
	return PolicyList{Total: total, Items: rows}
}

// DiffResult is the difference between two states of a GPO's registry policy.
type DiffResult struct {
	Computer []admx.Change `json:"computer"`
	User     []admx.Change `json:"user"`
	// Source names what was compared to what.
	Source string `json:"source"`
}

func polFromZip(raw []byte) (computer, user []admx.PolEntry, err error) {
	zr, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil {
		return nil, nil, err
	}
	for _, f := range zr.File {
		name := strings.ToLower(strings.ReplaceAll(f.Name, `\`, "/"))
		var dst *[]admx.PolEntry
		switch {
		case strings.HasSuffix(name, "/machine/registry.pol"):
			dst = &computer
		case strings.HasSuffix(name, "/user/registry.pol"):
			dst = &user
		default:
			continue
		}
		rc, err := f.Open()
		if err != nil {
			return nil, nil, err
		}
		b, err := io.ReadAll(io.LimitReader(rc, 16<<20))
		_ = rc.Close()
		if err != nil {
			return nil, nil, err
		}
		if *dst, err = admx.ParsePol(b); err != nil {
			return nil, nil, err
		}
	}
	return computer, user, nil
}

// Diff compares a GPO's registry policy as last read with one of its stored backups (or two backups). It names each changed value's
// setting when the templates are loaded. It needs gpo.manage, as a backup's content does.
func (s *Service) Diff(ctx context.Context, c access.Caller, device uuid.UUID, gpo string, backup, other *uuid.UUID) (*DiffResult, error) {
	var res *DiffResult
	var cat *admx.Catalog
	if k, _, err := s.Catalog(ctx, c, device); err == nil {
		cat = k
	}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		org, _, err := s.deviceFor(ctx, tx, c, device, rbac.PermGPOManage)
		if err != nil {
			return err
		}
		zipOf := func(id uuid.UUID) ([]admx.PolEntry, []admx.PolEntry, error) {
			var raw []byte
			var gid uuid.UUID
			if err := tx.QueryRow(ctx, `SELECT zip, gpo_id FROM gpo_backups WHERE id = $1 AND organization_id = $2`, id, org).Scan(&raw, &gid); err != nil {
				if errors.Is(err, pgx.ErrNoRows) {
					return nil, nil, apperr.NotFound()
				}
				return nil, nil, err
			}
			if !strings.EqualFold(gid.String(), gpo) {
				return nil, nil, apperr.Invalid("backupId", "That backup is of another GPO.")
			}
			return polFromZip(raw)
		}
		if backup == nil {
			return apperr.Invalid("backupId", "Say which backup to compare with.")
		}
		bc, bu, err := zipOf(*backup)
		if err != nil {
			return err
		}
		var nc, nu []admx.PolEntry
		source := "the backup and the GPO as last read"
		if other != nil {
			if nc, nu, err = zipOf(*other); err != nil {
				return err
			}
			source = "the two backups"
		} else {
			set, err := polIn(ctx, tx, device, gpo)
			if err != nil {
				return err
			}
			nc, nu = set.Computer, set.User
		}
		res = &DiffResult{Computer: admx.Diff(bc, nc, cat), User: admx.Diff(bu, nu, cat), Source: source}
		return nil
	})
	return res, wrap(err, "comparing registry policies")
}

// PlanRequest is a choice for a setting.
type PlanRequest struct {
	PolicyID string      `json:"policyId"`
	Scope    string      `json:"scope"`
	Choice   admx.Choice `json:"choice"`
}

// Plan is the registry operations a choice means; the console sends OpsText as the ops parameter of policy_apply.
type Plan struct {
	Ops     []admx.Op `json:"ops"`
	OpsText string    `json:"opsText"`
	Setting string    `json:"setting"`
}

// PlanChange turns a choice into operations, with the template rules of the catalog. It changes nothing.
func (s *Service) PlanChange(ctx context.Context, c access.Caller, device uuid.UUID, in PlanRequest) (*Plan, error) {
	cat, _, err := s.Catalog(ctx, c, device)
	if err != nil {
		return nil, err
	}
	p, ok := cat.Policy(in.PolicyID)
	if !ok {
		return nil, apperr.NotFound()
	}
	ops, err := p.Plan(in.Scope, in.Choice)
	if err != nil {
		return nil, apperr.Invalid("choice", err.Error())
	}
	text, err := json.Marshal(ops)
	if err != nil {
		return nil, err
	}
	if len(text) > maxOpsText {
		return nil, apperr.Invalid("choice", "This change is too large to send at once.")
	}
	if _, err := ParseOps(string(text), in.Scope); err != nil {
		return nil, err
	}
	disp := p.Display
	if len([]rune(disp)) > 200 {
		disp = string([]rune(disp)[:200])
	}
	return &Plan{Ops: ops, OpsText: string(text), Setting: disp}, nil
}

// PolicyDetail is a setting with its explanation, elements and state.
type PolicyDetail struct {
	Policy *admx.Policy `json:"policy"`
	Path   string       `json:"path"`
	// Computer and User are the setting's state in the GPO, when its registry policy was read.
	Computer *admx.State `json:"computer,omitempty"`
	User     *admx.State `json:"user,omitempty"`
}

// ExtraEntries lists the registry policy values of a GPO that no loaded template describes ("extra registry settings").
func ExtraEntries(c *admx.Catalog, entries []admx.PolEntry, limit int) []admx.PolEntry {
	var out []admx.PolEntry
	for _, e := range entries {
		if strings.HasPrefix(e.Value, "**") && !strings.HasPrefix(strings.ToLower(e.Value), "**del.") {
			continue
		}
		if c.Locate(e.Key, e.Value) == nil {
			out = append(out, e)
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return strings.ToLower(out[i].Key) < strings.ToLower(out[j].Key) })
	if len(out) > limit {
		out = out[:limit]
	}
	return out
}
