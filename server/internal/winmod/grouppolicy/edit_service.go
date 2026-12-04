package grouppolicy

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"sort"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/gpp"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secedit"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// checkEditPlan is the gate of an edit: the controller is only sent, and only imports, an edit the server planned for this GPO and this
// controller (the way a restore can only put back a backup the server holds).
func checkEditPlan(ctx context.Context, tx pgx.Tx, org, device uuid.UUID, short string, p map[string]any) error {
	tid, _ := p["transferId"].(string)
	q := `SELECT EXISTS (SELECT 1 FROM gpo_edit_plans WHERE organization_id = $1 AND device_id = $2 AND id = $3`
	args := []any{org, device, tid}
	if short == "backup_edit" {
		parts, _ := p["parts"].(json.Number)
		q += ` AND sha256 = $4 AND gpo_id = $5 AND parts = $6 AND area = $7`
		args = append(args, p["zipSha256"], p["id"], parts.String(), p["area"])
	}
	var ok bool
	if err := tx.QueryRow(ctx, q+`)`, args...).Scan(&ok); err != nil || !ok {
		return apperr.Invalid("params.transferId", "The server holds no such planned edit of this GPO.")
	}
	return nil
}

// planDiff is the diff the plan of a finished edit carried, for the audit row (capped).
func (s *Service) planDiff(ctx context.Context, tx pgx.Tx, org uuid.UUID, params map[string]any) string {
	tid, _ := params["transferId"].(string)
	var d []byte
	if err := tx.QueryRow(ctx, `SELECT diff FROM gpo_edit_plans WHERE organization_id = $1 AND id = $2`, org, tid).Scan(&d); err != nil {
		return ""
	}
	if len(d) > 8<<10 {
		return string(d[:8<<10])
	}
	return string(d)
}

// readFiles reads the files of an area from the GPO's last backup_read result.
func readFiles(ctx context.Context, tx pgx.Tx, device uuid.UUID, gpo, area string) (*BackupRead, map[string][]byte, error) {
	raw, err := json.Marshal(map[string]string{"id": gpo, "area": area})
	if err != nil {
		return nil, nil, err
	}
	key, err := winmod.ParamsKey(raw)
	if err != nil {
		return nil, nil, err
	}
	var data []byte
	if err := tx.QueryRow(ctx, `SELECT data FROM windows_module_snapshots WHERE device_id = $1 AND action = 'group_policy.backup_read' AND params_hash = $2`, device, key).Scan(&data); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil, apperr.Conflict("not_read", "Read this GPO's settings first.")
		}
		return nil, nil, err
	}
	var br BackupRead
	if err := json.Unmarshal(data, &br); err != nil {
		return nil, nil, err
	}
	files := map[string][]byte{}
	for _, f := range br.Files {
		gz, err := base64.StdEncoding.DecodeString(f.GZ)
		if err != nil {
			return nil, nil, apperr.Conflict("bad_file", "A file of the GPO could not be read.")
		}
		b, err := gunzipLimited(gz, 64<<10)
		if err != nil || sum(b) != f.SHA256 {
			return nil, nil, apperr.Conflict("bad_file", "A file of the GPO did not arrive intact. Read the GPO again.")
		}
		files[f.Path] = b
	}
	return &br, files, nil
}

// SettingValue is a typed setting with what the GPO has for it.
type SettingValue struct {
	secedit.Setting
	Value   any  `json:"value"`
	Present bool `json:"present"`
}

// SecurityModel is the Security Settings of a GPO, as the typed editor shows them.
type SecurityModel struct {
	Versions    Versions                  `json:"versions"`
	HasFile     bool                      `json:"hasFile"`
	Settings    []SettingValue            `json:"settings"`
	Groups      []secedit.RestrictedGroup `json:"groups"`
	Services    []secedit.ServiceSetting  `json:"services"`
	Permissions []secedit.Permission      `json:"permissions"`
	WellKnown   []map[string]string       `json:"wellKnown"`
}

// AuditItem is one audit subcategory and what the GPO sets for it (nil: not configured).
type AuditItem struct {
	secedit.AuditSub
	Value *int `json:"value"`
}

// AuditModel is the advanced audit policy of a GPO.
type AuditModel struct {
	Versions Versions    `json:"versions"`
	HasFile  bool        `json:"hasFile"`
	Items    []AuditItem `json:"items"`
}

// ScriptRow is a script of a list.
type ScriptRow struct {
	Cmd        string  `json:"cmd"`
	Params     string  `json:"params"`
	PowerShell bool    `json:"powershell"`
	InGPO      bool    `json:"inGpo"`
	Body       *string `json:"body"`
}

// ScriptKindModel is the scripts of one kind.
type ScriptKindModel struct {
	Kind    string      `json:"kind"`
	Side    string      `json:"side"`
	Entries []ScriptRow `json:"entries"`
}

// ScriptsModel is the scripts of a GPO.
type ScriptsModel struct {
	Versions Versions          `json:"versions"`
	Kinds    []ScriptKindModel `json:"kinds"`
}

// BuildSecurityModel reads the typed settings from a GPO's files.
func BuildSecurityModel(br *BackupRead, files map[string][]byte) (*SecurityModel, error) {
	f := secedit.NewINF()
	b, has := files[pathGptTmpl]
	if has {
		var err error
		if f, err = secedit.ParseINF(b); err != nil {
			return nil, apperr.Conflict("bad_file", "The GPO's security settings file could not be read.")
		}
	}
	m := &SecurityModel{Versions: br.Versions, HasFile: has, Groups: f.RestrictedGroups(), Services: f.Services(), Permissions: f.Permissions()}
	for _, s := range secedit.Catalog() {
		v, ok := f.Value(s)
		m.Settings = append(m.Settings, SettingValue{Setting: s, Value: v, Present: ok})
	}
	for _, w := range secedit.WellKnown {
		m.WellKnown = append(m.WellKnown, map[string]string{"sid": w.SID, "name": w.Name})
	}
	return m, nil
}

// BuildAuditModel reads the audit policy from a GPO's files.
func BuildAuditModel(br *BackupRead, files map[string][]byte) (*AuditModel, error) {
	a := secedit.NewAudit()
	b, has := files[pathAudit]
	if has {
		var err error
		if a, err = secedit.ParseAudit(b); err != nil {
			return nil, apperr.Conflict("bad_file", "The GPO's audit policy file could not be read.")
		}
	}
	m := &AuditModel{Versions: br.Versions, HasFile: has}
	for _, sub := range secedit.AuditSubcategories {
		it := AuditItem{AuditSub: sub}
		if v, ok := a.Value(sub.GUID); ok {
			it.Value = &v
		}
		m.Items = append(m.Items, it)
	}
	return m, nil
}

// BuildScriptsModel reads the scripts, and the text of those kept in the GPO.
func BuildScriptsModel(br *BackupRead, files map[string][]byte) (*ScriptsModel, error) {
	m := &ScriptsModel{Versions: br.Versions}
	for _, k := range secedit.ScriptKinds {
		km := ScriptKindModel{Kind: k.Kind, Side: k.Side, Entries: []ScriptRow{}}
		for _, ini := range []struct {
			file string
			ps   bool
		}{{"scripts.ini", false}, {"psscripts.ini", true}} {
			b, ok := files[k.Side+"/Scripts/"+ini.file]
			if !ok {
				continue
			}
			f, err := secedit.ParseINF(b)
			if err != nil {
				return nil, apperr.Conflict("bad_file", "A script list of the GPO could not be read.")
			}
			for _, e := range f.ScriptList(k.Kind) {
				row := ScriptRow{Cmd: e.Cmd, Params: e.Params, PowerShell: ini.ps, InGPO: secedit.InGPO(e.Cmd)}
				if row.InGPO {
					if body, ok := files[scriptsPath(k.Kind, k.Kind+"/"+e.Cmd)]; ok {
						text := strings.TrimPrefix(string(body), "\xef\xbb\xbf")
						row.Body = &text
					}
				}
				km.Entries = append(km.Entries, row)
			}
		}
		m.Kinds = append(m.Kinds, km)
	}
	return m, nil
}

// EditModel reads one area of a GPO from its last backup_read result. It needs gpo.view.
func (s *Service) EditModel(ctx context.Context, c access.Caller, device uuid.UUID, gpo, area string) (any, error) {
	if _, err := uuid.Parse(gpo); err != nil {
		return nil, apperr.Invalid("gpoId", "This is not a GPO identifier.")
	}
	var out any
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, _, err := s.deviceFor(ctx, tx, c, device, rbac.PermGPOView); err != nil {
			return err
		}
		br, files, err := readFiles(ctx, tx, device, strings.ToLower(gpo), area)
		if err != nil {
			return err
		}
		if br.TooLarge {
			return apperr.Conflict("too_large", "This GPO's settings files are too large for EasyRMM to edit. Use the Group Policy Management Console.")
		}
		switch area {
		case AreaSecurity:
			out, err = BuildSecurityModel(br, files)
		case AreaAudit:
			out, err = BuildAuditModel(br, files)
		case AreaScripts:
			out, err = BuildScriptsModel(br, files)
		case AreaPreferences:
			out, err = BuildPrefModel(br, files)
		case AreaFirewall:
			out, err = BuildFirewallModel(br, files)
		case AreaRedirection:
			out, err = BuildRedirectModel(br, files)
		default:
			err = apperr.Invalid("area", "Choose security, audit, scripts, preferences, firewall or redirection.")
		}
		return err
	})
	return out, wrap(err, "reading a GPO's settings files")
}

// EditPlan is a planned edit: what to send to the controller and what it changes.
type EditPlan struct {
	TransferID uuid.UUID  `json:"transferId"`
	Parts      int        `json:"parts"`
	ZipSHA256  string     `json:"zipSha256"`
	Summary    string     `json:"summary"`
	Diff       []DiffLine `json:"diff"`
	Versions   Versions   `json:"versions"`
	Area       string     `json:"area"`
}

// PlanEdit builds the payload of a typed change and keeps it until it runs. It changes nothing on the controller. It needs gpo.manage.
func (s *Service) PlanEdit(ctx context.Context, c access.Caller, device uuid.UUID, req EditRequest) (*EditPlan, error) {
	if _, err := uuid.Parse(req.GPOID); err != nil {
		return nil, apperr.Invalid("gpoId", "This is not a GPO identifier.")
	}
	var plan *EditPlan
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		org, site, err := s.deviceFor(ctx, tx, c, device, rbac.PermGPOManage)
		if err != nil {
			return err
		}
		br, files, err := readFiles(ctx, tx, device, strings.ToLower(req.GPOID), req.Area)
		if err != nil {
			return err
		}
		if br.TooLarge {
			return apperr.Conflict("too_large", "This GPO's settings files are too large for EasyRMM to edit. Use the Group Policy Management Console.")
		}
		out, err := BuildEdit(req, files)
		if err != nil {
			return err
		}
		id := uuid.New()
		parts := chunks(len(out.Zip))
		diff, err := json.Marshal(out.Diff)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM gpo_edit_plans WHERE created_at < now() - interval '2 days'`); err != nil {
			return err
		}
		var by *uuid.UUID
		if c.Actor.ID != uuid.Nil {
			by = &c.Actor.ID
		}
		if _, err := tx.Exec(ctx, `INSERT INTO gpo_edit_plans (id, organization_id, site_id, device_id, gpo_id, area, summary, diff, sha256, size_bytes, parts, zip, created_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)`,
			id, org, site, device, strings.ToLower(req.GPOID), req.Area, truncate(out.Summary, 2000), diff, out.SHA256, len(out.Zip), parts, out.Zip, by); err != nil {
			return err
		}
		plan = &EditPlan{TransferID: id, Parts: parts, ZipSHA256: out.SHA256, Summary: out.Summary, Diff: out.Diff, Versions: br.Versions, Area: req.Area}
		return nil
	})
	return plan, wrap(err, "planning an edit")
}

// EditChunk returns piece index of a planned edit, in base64, to be sent to the controller. It needs gpo.manage, as running the edit does,
// so the second person who approves it can send the pieces too.
func (s *Service) EditChunk(ctx context.Context, c access.Caller, device, plan uuid.UUID, index int) (*Chunk, error) {
	var out *Chunk
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		org, _, err := s.deviceFor(ctx, tx, c, device, rbac.PermGPOManage)
		if err != nil {
			return err
		}
		var raw []byte
		if err := tx.QueryRow(ctx, `SELECT zip FROM gpo_edit_plans WHERE id = $1 AND organization_id = $2 AND device_id = $3`, plan, org, device).Scan(&raw); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return apperr.NotFound()
			}
			return err
		}
		b64 := base64.StdEncoding.EncodeToString(raw)
		n := chunks(len(raw))
		if index < 0 || index >= n {
			return apperr.NotFound()
		}
		end := min((index+1)*ChunkChars, len(b64))
		out = &Chunk{Index: index, Count: n, Chunk: b64[index*ChunkChars : end]}
		return nil
	})
	return out, wrap(err, "reading a planned edit")
}

// PrefFile is one preference file of a GPO and its items.
type PrefFile struct {
	File  string     `json:"file"`
	Side  string     `json:"side"`
	Group string     `json:"group"`
	Items []gpp.Item `json:"items"`
}

// PrefModel is the Preferences of a GPO.
type PrefModel struct {
	Versions Versions   `json:"versions"`
	Files    []PrefFile `json:"files"`
	// Kinds are the preference types a new item can be made for, with the class identifiers and file paths of MS-GPPREF.
	Kinds []gpp.Kind `json:"kinds"`
}

// BuildPrefModel reads the items of every preference file the controller returned. A file that cannot be read is skipped and named in
// the model as having no items, so one damaged file does not hide the rest.
func BuildPrefModel(br *BackupRead, files map[string][]byte) (*PrefModel, error) {
	m := &PrefModel{Versions: br.Versions, Files: []PrefFile{}, Kinds: gpp.Kinds}
	var paths []string
	for p := range files {
		if PrefPathRe.MatchString(p) {
			paths = append(paths, p)
		}
	}
	sort.Strings(paths)
	for _, p := range paths {
		parts := strings.Split(p, "/")
		pf := PrefFile{File: p, Side: parts[0], Group: parts[2], Items: []gpp.Item{}}
		if f, err := gpp.Parse(files[p]); err == nil {
			pf.Items = f.Items()
		}
		m.Files = append(m.Files, pf)
	}
	return m, nil
}
