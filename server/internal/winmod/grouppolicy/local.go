package grouppolicy

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secedit"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The local policy editor (ADR-0083 section 6, slice 7): a computer's own policy, for a computer outside a domain. What is built is what
// a supported, documented tool does without a guess: the computer's own administrative templates (read, and shown with the state of the
// local Registry.pol, read only), and its Security Settings, read with `secedit /export` and changed with `secedit /configure` from an INF
// of only the settings to set, built by the typed engine. Registry-based local policy is not changed: the one documented route is the
// IGroupPolicyObject COM interface, and its member layout is not verified here (ADR-0083, amendment 30).

// LocalStatus is group_policy.local_status's result.
type LocalStatus struct {
	Computer          string `json:"computer"`
	DomainJoined      bool   `json:"domainJoined"`
	Domain            string `json:"domain"`
	DomainRole        int    `json:"domainRole"`
	ProductType       int    `json:"productType"`
	MachinePolicyFile bool   `json:"machinePolicyFile"`
	UserPolicyFile    bool   `json:"userPolicyFile"`
	Secedit           bool   `json:"secedit"`
}

// LocalPolRead is group_policy.local_pol_read's result: the computer's own Registry.pol files.
type LocalPolRead struct {
	DomainJoined bool    `json:"domainJoined"`
	Computer     PolFile `json:"computer"`
	User         PolFile `json:"user"`
}

// LocalSecurityRead is group_policy.local_secedit_read's result: the export of the local security policy, gzip in base64.
type LocalSecurityRead struct {
	DomainJoined bool   `json:"domainJoined"`
	Size         int    `json:"size"`
	SHA256       string `json:"sha256"`
	TooLarge     bool   `json:"tooLarge"`
	GZ           string `json:"gz"`
}

// LocalApplied is group_policy.local_secedit_apply's result.
type LocalApplied struct {
	Summary  string            `json:"summary"`
	Before   map[string]string `json:"before"`
	After    map[string]string `json:"after"`
	Verified bool              `json:"verified"`
	Notes    []string          `json:"notes"`
}

const maxDelta = 64 << 10

// allowedDeltaSections are the sections a change may carry besides the header: the ones the typed catalogue places a setting in.
var allowedDeltaSections = map[string]bool{"unicode": true, "version": true, "system access": true, "kerberos policy": true, "registry values": true, "privilege rights": true}

// BuildLocalDelta makes the INF `secedit /configure` applies: only the settings to set, from the typed catalogue, each checked.
func BuildLocalDelta(ops []secedit.Op) ([]byte, error) {
	if len(ops) == 0 || len(ops) > 100 {
		return nil, bad("A change has from 1 to 100 settings.")
	}
	f := secedit.NewINF()
	for _, op := range ops {
		if op.Remove {
			return nil, bad("A local setting is set to a value; it cannot be left Not configured, as the local database has no such state.")
		}
	}
	if err := secedit.Apply(f, ops); err != nil {
		return nil, bad(err.Error())
	}
	return f.Bytes(), nil
}

// CheckLocalDelta says why an INF is not one a change may send: a section outside the catalogue's, a key it does not know, or a value the
// catalogue refuses. It is the server's check of what the computer is asked to configure, however the request was made.
func CheckLocalDelta(b []byte) error {
	f, err := secedit.ParseINF(b)
	if err != nil {
		return bad("The change is not a settings file.")
	}
	lines := 0
	for _, s := range f.Sections {
		name := strings.ToLower(s.Name)
		if !allowedDeltaSections[name] {
			return bad("The change names a section (" + s.Name + ") that is not a setting this editor changes.")
		}
		if name == "unicode" || name == "version" {
			continue
		}
		for _, l := range s.Lines {
			if l.KV {
				lines++
			} else if strings.TrimSpace(l.Raw) != "" {
				return bad("The change holds a line that is not a setting.")
			}
		}
	}
	found := 0
	for _, s := range secedit.Catalogue() {
		v, ok := f.Value(s)
		if !ok {
			if _, present := f.Get(s.Section, s.Key); present {
				return bad("The value of " + s.Label + " is not readable.")
			}
			continue
		}
		found++
		if msg, _ := secedit.CheckValue(s, v); msg != "" {
			return bad(s.Label + ": " + msg)
		}
	}
	// a principals setting may be empty ("no one"), which Value reads as present too
	if found != lines {
		return bad("The change holds a setting this editor does not know.")
	}
	if found == 0 {
		return bad("The change sets nothing.")
	}
	return nil
}

func gunzipB64(text string, limit int64) ([]byte, error) {
	gz, err := base64.StdEncoding.DecodeString(text)
	if err != nil {
		return nil, err
	}
	return gunzipLimited(gz, limit)
}

var (
	pInf    = winmod.Param{Name: "inf", Type: winmod.Text, Required: true, Min: 8, Max: 12000, Pattern: b64Chunk}
	pInfSha = winmod.Param{Name: "infSha256", Type: winmod.Text, Required: true, Pattern: sha256Hex, Max: 64}
)

func guardLocalApply(p map[string]any) error {
	text, _ := p["inf"].(string)
	b, err := gunzipB64(text, maxDelta)
	if err != nil {
		return bad("The change did not arrive as gzip in base64.")
	}
	if sum(b) != p["infSha256"] {
		return bad("The change does not match its hash.")
	}
	return CheckLocalDelta(b)
}

func guardLocalPolicy(p map[string]any) error {
	scope, _ := p["scope"].(string)
	text, _ := p["ops"].(string)
	_, err := ParseOps(text, scope)
	return err
}

func localActions() []winmod.Action {
	status := read("local_status", "Read a computer's local policy facts", 60)
	status.Decode = winmod.Typed[LocalStatus]()

	pol := read("local_pol_read", "Read a computer's local registry policy files", 60)
	pol.Decode, pol.Freshness = winmod.Typed[LocalPolRead](), time.Minute

	sec := read("local_secedit_read", "Read a computer's local security policy", 120)
	sec.Decode, sec.Freshness = winmod.Typed[LocalSecurityRead](), time.Minute

	apply := write("local_secedit_apply", "Change a computer's local security policy", 300, rbac.PermGPOManage, []winmod.Param{pInf, pInfSha, pReason})
	apply.Decode, apply.Check = winmod.Typed[LocalApplied](), guardLocalApply
	// The registry-based local policy: planned by the same engine as a GPO's templates (PlanChange), applied through IGroupPolicyObject.
	policy := write("local_policy_apply", "Change a setting in a computer's local registry policy", 300, rbac.PermGPOManage, []winmod.Param{pRegScope, pOps, pSetting, pReason})
	policy.Decode, policy.Check = winmod.Typed[LocalApplied](), guardLocalPolicy
	return []winmod.Action{status, pol, sec, apply, policy}
}

// anyWindowsFor loads a Windows device the caller may use the module on, with no role needed: the local editor and the computer's own
// templates are for any Windows computer (the domain controller rule of deviceFor is for changes to a domain's GPOs).
func (s *Service) anyWindowsFor(ctx context.Context, tx pgx.Tx, c access.Caller, device uuid.UUID, perm rbac.Permission) (org, site uuid.UUID, err error) {
	if err = tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1 AND platform = 'windows'`, device).Scan(&org, &site); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return uuid.Nil, uuid.Nil, apperr.NotFound()
		}
		return uuid.Nil, uuid.Nil, err
	}
	if !c.Can(perm, rbac.Site(org, site)) || !s.mods.Allowed(ctx, org, site, "group_policy") {
		return uuid.Nil, uuid.Nil, apperr.NotFound()
	}
	return org, site, nil
}

func localSnapshot(ctx context.Context, tx pgx.Tx, device uuid.UUID, action string) ([]byte, error) {
	var data []byte
	if err := tx.QueryRow(ctx, `SELECT data FROM windows_module_snapshots WHERE device_id = $1 AND action = $2 AND params_hash = ''`, device, action).Scan(&data); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, apperr.Conflict("not_read", "Read this computer's local policy first.")
		}
		return nil, err
	}
	return data, nil
}

func localExport(ctx context.Context, tx pgx.Tx, device uuid.UUID) (*LocalSecurityRead, []byte, error) {
	data, err := localSnapshot(ctx, tx, device, "group_policy.local_secedit_read")
	if err != nil {
		return nil, nil, err
	}
	var r LocalSecurityRead
	if err := json.Unmarshal(data, &r); err != nil {
		return nil, nil, err
	}
	if r.TooLarge || r.GZ == "" {
		return &r, nil, apperr.Conflict("too_large", "This computer's local security policy is too large for EasyRMM to read.")
	}
	b, err := gunzipB64(r.GZ, secedit.MaxFile)
	if err != nil || sum(b) != r.SHA256 {
		return &r, nil, apperr.Conflict("bad_file", "The local security policy did not arrive intact. Read it again.")
	}
	return &r, b, nil
}

// LocalSecurity is the local security policy as the typed editor shows it.
type LocalSecurity struct {
	DomainJoined bool                `json:"domainJoined"`
	Settings     []SettingValue      `json:"settings"`
	WellKnown    []map[string]string `json:"wellKnown"`
}

// LocalSecurityModel reads the typed settings from the computer's last export. It needs gpo.view.
func (s *Service) LocalSecurityModel(ctx context.Context, c access.Caller, device uuid.UUID) (*LocalSecurity, error) {
	var out *LocalSecurity
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, _, err := s.anyWindowsFor(ctx, tx, c, device, rbac.PermGPOView); err != nil {
			return err
		}
		r, b, err := localExport(ctx, tx, device)
		if err != nil {
			return err
		}
		m, err := BuildSecurityModel(&BackupRead{}, map[string][]byte{pathGptTmpl: b})
		if err != nil {
			return err
		}
		out = &LocalSecurity{DomainJoined: r.DomainJoined, Settings: m.Settings, WellKnown: m.WellKnown}
		return nil
	})
	return out, wrap(err, "reading the local security policy")
}

// LocalPlan is a planned local change: the INF to send and what it changes.
type LocalPlan struct {
	INF       string     `json:"inf"`
	INFSHA256 string     `json:"infSha256"`
	Diff      []DiffLine `json:"diff"`
}

// PlanLocalSecurity builds the INF of a change and its diff against the computer's last export. It changes nothing. It needs gpo.manage.
func (s *Service) PlanLocalSecurity(ctx context.Context, c access.Caller, device uuid.UUID, ops []secedit.Op) (*LocalPlan, error) {
	var plan *LocalPlan
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, _, err := s.anyWindowsFor(ctx, tx, c, device, rbac.PermGPOManage); err != nil {
			return err
		}
		r, cur, err := localExport(ctx, tx, device)
		if err != nil {
			return err
		}
		if r.DomainJoined {
			return apperr.Conflict("domain_joined", "This computer is joined to a domain, whose policy overrides the local one. Change the domain's GPO instead.")
		}
		delta, err := BuildLocalDelta(ops)
		if err != nil {
			return err
		}
		if err := CheckLocalDelta(delta); err != nil {
			return err
		}
		// The diff is the keys the change sets, as the export has them and as they will be.
		have, _ := secedit.ParseINF(cur)
		want, _ := secedit.ParseINF(delta)
		var diff []DiffLine
		for _, sec := range want.Sections {
			for _, l := range sec.Lines {
				if !l.KV || strings.EqualFold(sec.Name, "unicode") || strings.EqualFold(sec.Name, "version") {
					continue
				}
				if old, ok := have.Get(sec.Name, l.Key); ok {
					if old == l.Value {
						continue
					}
					diff = append(diff, DiffLine{File: sec.Name, Op: "-", Text: l.Key + " = " + old})
				}
				diff = append(diff, DiffLine{File: sec.Name, Op: "+", Text: l.Key + " = " + l.Value})
			}
		}
		if len(diff) == 0 {
			return bad("That changes nothing.")
		}
		var gz bytes.Buffer
		if err := gzipTo(&gz, delta); err != nil {
			return err
		}
		plan = &LocalPlan{INF: base64.StdEncoding.EncodeToString(gz.Bytes()), INFSHA256: sum(delta), Diff: diff}
		if len(plan.INF) > 12000 {
			return bad("This change is too large to send at once. Change fewer settings.")
		}
		return nil
	})
	return plan, wrap(err, "planning a local change")
}

// polInLocal reads the computer's own Registry.pol files from the last local_pol_read result.
func polInLocal(ctx context.Context, tx pgx.Tx, device uuid.UUID) (*PolSet, error) {
	data, err := localSnapshot(ctx, tx, device, "group_policy.local_pol_read")
	if err != nil {
		return nil, err
	}
	var r LocalPolRead
	if err := json.Unmarshal(data, &r); err != nil {
		return nil, err
	}
	set := &PolSet{TooLarge: r.Computer.TooLarge || r.User.TooLarge}
	if set.Computer, err = parsePolFile(r.Computer); err != nil {
		return nil, apperr.Conflict("bad_policy_file", "The computer's registry policy file could not be read.")
	}
	if set.User, err = parsePolFile(r.User); err != nil {
		return nil, apperr.Conflict("bad_policy_file", "The user registry policy file could not be read.")
	}
	return set, nil
}

// localAuditDetails adds to the audit row of a finished local change the settings it set.
func localAuditDetails(params map[string]any, d map[string]any) {
	if ops, ok := params["ops"].(string); ok {
		// the registry policy change: the operations the setting's template planned
		if len(ops) > 8<<10 {
			ops = ops[:8<<10]
		}
		d["set"], d["scope"] = ops, params["scope"]
		return
	}
	text, _ := params["inf"].(string)
	b, err := gunzipB64(text, maxDelta)
	if err != nil {
		return
	}
	f, err := secedit.ParseINF(b)
	if err != nil {
		return
	}
	var lines []string
	for _, sec := range f.Sections {
		if strings.EqualFold(sec.Name, "unicode") || strings.EqualFold(sec.Name, "version") {
			continue
		}
		for _, l := range sec.Lines {
			if l.KV {
				lines = append(lines, "["+sec.Name+"] "+l.Key+" = "+l.Value)
			}
		}
	}
	joined := strings.Join(lines, "\n")
	if len(joined) > 8<<10 {
		joined = joined[:8<<10]
	}
	d["set"] = joined
}

func gzipTo(w io.Writer, b []byte) error {
	z := gzip.NewWriter(w)
	if _, err := z.Write(b); err != nil {
		return err
	}
	return z.Close()
}
