package jobs

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The registry editor's writes (ADR-0067, slice 2): create, change and delete
// keys and values, with a prepare before and a backup in every change, and
// undo from the backup. The agent checks everything again; the server decides
// what needs step-up and puts protectedConfirmed in the signed input only
// after it.

// openChangesPerDevice is how many registry changes may wait or run at once
// on one device.
const openChangesPerDevice = 3

// RegistryValueIn is a value the console typed: the one field of its type.
type RegistryValueIn struct {
	Text    *string  `json:"text,omitempty"`
	Items   []string `json:"items,omitempty"`
	Number  *uint32  `json:"number,omitempty"`
	Decimal string   `json:"decimal,omitempty"`
	Base64  *string  `json:"base64,omitempty"`
}

// RegistryItemIn is one item of a change the console asks for.
type RegistryItemIn struct {
	// Action is create_key, set_value, delete_value or delete_key.
	Action string           `json:"action"`
	Path   []string         `json:"path"`
	Name   *string          `json:"name,omitempty"`
	Type   uint32           `json:"type,omitempty"`
	Value  *RegistryValueIn `json:"value,omitempty"`
	// Expect is what the prepare the person saw said was there.
	Expect *agentproto.RegExpect `json:"expect,omitempty"`
}

// RegistryChangeInput asks for one change of a device's registry.
type RegistryChangeInput struct {
	DeviceID uuid.UUID        `json:"-"`
	Hive     string           `json:"hive"`
	View     string           `json:"view"`
	Items    []RegistryItemIn `json:"items"`
	// ConfirmName is the device's name, typed, for a change that touches a
	// protected key.
	ConfirmName string `json:"confirmName"`
}

// RegistryChangeRun is what a new change answers: the run to follow.
type RegistryChangeRun struct {
	JobID     uuid.UUID `json:"jobId"`
	RunID     uuid.UUID `json:"runId"`
	Items     int       `json:"items"`
	Protected bool      `json:"protected"`
	ExpiresAt time.Time `json:"expiresAt"`
}

func isDelete(action string) bool {
	return action == agentproto.ActDeleteKey || action == agentproto.ActRemoveCreate
}

// buildItems turns the console's items into the agent's.
func buildItems(in []RegistryItemIn) ([]agentproto.RegItem, error) {
	if len(in) == 0 || len(in) > agentproto.RegMaxItems {
		return nil, apperr.Invalid("items", fmt.Sprintf("A change holds 1 to %d items.", agentproto.RegMaxItems))
	}
	out := make([]agentproto.RegItem, 0, len(in))
	for i, it := range in {
		field := fmt.Sprintf("items[%d]", i)
		switch it.Action {
		case agentproto.ActCreateKey, agentproto.ActSetValue, agentproto.ActDeleteValue, agentproto.ActDeleteKey:
		default:
			return nil, apperr.Invalid(field, "That action is not one the editor makes.")
		}
		x := agentproto.RegItem{Action: it.Action, Path: it.Path, Name: it.Name, Expect: it.Expect}
		if it.Path == nil {
			x.Path = []string{}
		}
		if it.Action == agentproto.ActSetValue {
			if it.Value == nil {
				return nil, apperr.Invalid(field, "Give the value to write.")
			}
			v := *it.Value
			data, err := agentproto.DataFor(it.Type, v.Text, v.Items, v.Number, v.Decimal, v.Base64)
			if err != nil {
				return nil, apperr.Invalid(field, "That value cannot be written: "+err.Error()+".")
			}
			x.Type, x.Data = it.Type, base64.StdEncoding.EncodeToString(data)
		} else if it.Value != nil || it.Type != 0 {
			return nil, apperr.Invalid(field, "Only a set carries a value.")
		}
		if err := x.Check(); err != nil {
			return nil, apperr.Invalid(field, strings.TrimPrefix(err.Error(), "agentproto: the registry input is not valid: "))
		}
		out = append(out, x)
	}
	return out, nil
}

// protectedWhy lists why each item of a change needs step-up, "" for one that
// does not.
func protectedWhy(in agentproto.RegistryInput) []string {
	out := make([]string, len(in.Items))
	for i, it := range in.Items {
		out[i] = registryrules.Protected(registryrules.Hive(in.Hive), it.Path, isDelete(it.Action))
	}
	return out
}

func cutRunes(s string, n int) string {
	if r := []rune(s); len(r) > n {
		return string(r[:n])
	}
	return s
}

// valueSummary says what a record may hold about data: its type and size; a
// number for REG_DWORD and REG_QWORD; string data cut to 1,024 characters when
// text says it may (a protected path), never for a masked name.
func valueSummary(name string, typ uint32, data []byte, text bool) map[string]any {
	m := map[string]any{"type": typ, "size": len(data)}
	switch typ {
	case registryrules.TypeDWord:
		if len(data) == 4 {
			m["number"] = strconv.FormatUint(uint64(uint32(data[0])|uint32(data[1])<<8|uint32(data[2])<<16|uint32(data[3])<<24), 10)
		}
	case registryrules.TypeQWord:
		if len(data) == 8 {
			var n uint64
			for i := 7; i >= 0; i-- {
				n = n<<8 | uint64(data[i])
			}
			m["number"] = strconv.FormatUint(n, 10)
		}
	case registryrules.TypeSZ, registryrules.TypeExpandSZ, registryrules.TypeMultiSZ:
		if text && !registryrules.IsMasked(name, typ) {
			m["data"] = cutRunes(agentproto.SafeText(agentproto.DisplayUTF16(data)), 1024)
		}
	}
	return m
}

// changeAudit is the record of a change being created (registry.change): the
// device, where, what, and the new type, size and number of each item; string
// data only on a protected path.
func changeAudit(in agentproto.RegistryInput, why []string, steppedUp bool, device string) map[string]any {
	items := make([]map[string]any, 0, 20)
	protected := 0
	for i, it := range in.Items {
		if why[i] != "" {
			protected++
		}
		if len(items) == 20 {
			continue
		}
		m := map[string]any{"action": it.Action, "path": cutRunes(strings.Join(it.Path, `\`), registryrules.MaxPathChars)}
		if it.Name != nil {
			m["valueName"] = cutRunes(*it.Name, 1024)
		}
		if it.Action == agentproto.ActSetValue {
			if data, err := it.ItemData(); err == nil {
				for k, v := range valueSummary(*it.Name, it.Type, data, why[i] != "") {
					m["new"+strings.ToUpper(k[:1])+k[1:]] = v
				}
			}
		}
		if why[i] != "" {
			m["protected"] = true
		}
		items = append(items, m)
	}
	d := map[string]any{"device": device, "hive": in.Hive, "view": in.View, "operation": agentproto.RegOpChange, "itemCount": len(in.Items),
		"items": items, "protectedItems": protected, "steppedUp": steppedUp}
	if in.Undoes != "" {
		d["undoes"] = in.Undoes
	}
	return d
}

// CreateRegistryChange asks one Windows device to change its registry. The
// caller needs registry.edit at the device's site; a refused path is refused
// and recorded; a protected one needs step-up and the device's name typed.
func (s *Service) CreateRegistryChange(ctx context.Context, c access.Caller, in RegistryChangeInput) (*RegistryChangeRun, error) {
	items, err := buildItems(in.Items)
	if err != nil {
		return nil, err
	}
	if in.View == "" {
		in.View = string(registryrules.View64)
	}
	input := agentproto.RegistryInput{V: agentproto.RegistryWriteVersion, Op: agentproto.RegOpChange, Hive: in.Hive, View: in.View, Path: []string{},
		Items: items, Rules: registryrules.Version}
	if err := input.Check(); err != nil {
		return nil, apperr.Invalid("input", strings.TrimPrefix(err.Error(), "agentproto: the registry input is not valid: "))
	}
	return s.createChange(ctx, c, in.DeviceID, input, in.ConfirmName, nil, nil)
}

// createChange is the shared end of a change and an undo: refusals, step-up,
// the signed input, the run.
func (s *Service) createChange(ctx context.Context, c access.Caller, device uuid.UUID, input agentproto.RegistryInput, confirmName string, imp *importAudit, sizeInput []byte) (*RegistryChangeRun, error) {
	kind := Kinds[KindRegistryChange]
	if r := input.Refused(); r != nil {
		first := input
		for _, it := range input.Items {
			if registryrules.Check(registryrules.Hive(input.Hive), registryrules.View(input.View), it.Path) != nil {
				first.Path = it.Path
				break
			}
		}
		s.recordRegistryRefusal(ctx, c, device, first, r)
		return nil, apperr.Invalid("path", "Refused by EasyRMM: "+r.Rule+". The registry editor never changes it.")
	}
	why := protectedWhy(input)
	protectedKey := false
	for _, w := range why {
		protectedKey = protectedKey || w != ""
	}
	// Putting back a masked value needs step-up, as showing it does; its
	// data goes into the signed payload without being shown.
	maskedBack := hasMaskedRefs(input)
	needsStepUp := protectedKey || maskedBack
	sp := &spec{
		kind: KindRegistryChange, name: "Registry change", args: []string{}, timeout: int(kind.Timeout.Seconds()),
		executor: ExecBuiltin, builtin: kind.Builtin, lane: agentproto.LaneQuick, ttl: kind.WaitDefault, auditAction: kind.AuditAction,
	}
	r := rule{perm: rbac.PermRegistryEdit, verb: "change the registry", platforms: kind.Platforms, runsOn: "The registry editor runs on",
		requires: kind.needs(), what: "the registry editor", cannot: "change the registry"}
	ids := []uuid.UUID{device}
	var protected bool
	job, err := s.create(ctx, c, ids, 1, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		ts, err := s.targets(ctx, tx, c, ids, r)
		if err != nil {
			return nil, err
		}
		t := ts[0]
		if !devscope.Allowed(t.org) {
			return nil, apperr.Invalid("deviceIds", t.name+" is in an organization that is outside the development scope, where registry changes are not made.")
		}
		var open int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM job_runs r JOIN jobs j ON j.id = r.job_id
			WHERE j.kind = $1 AND r.device_id = $2 AND r.status IN ('queued', 'sent', 'running')`, KindRegistryChange, device).Scan(&open); err != nil {
			return nil, err
		}
		if open >= openChangesPerDevice {
			return nil, apperr.Conflict("changes_open", "Wait for the changes already waiting on this device to finish.")
		}
		in := input
		if needsStepUp {
			if s.stepUp == nil {
				return nil, apperr.Invalid("confirmName", "Step-up is not available, so a protected key cannot be changed.")
			}
			if err := s.stepUp.VerifyStepUp(ctx); err != nil {
				return nil, err
			}
			if protectedKey {
				if !strings.EqualFold(strings.TrimSpace(confirmName), t.name) {
					return nil, apperr.Invalid("confirmName", "Type the device's name, "+t.name+", to change a protected key.")
				}
				in.ProtectedConfirmed, protected = true, true
			}
		}
		body, err := json.Marshal(in)
		if err != nil {
			return nil, err
		}
		if len(body) > agentproto.MaxInputBytes {
			return nil, apperr.Invalid("input", "The change is too large.")
		}
		// A secret the person typed for a masked value is not kept in the
		// input: it goes into the masked store behind a reference, and the
		// delivery puts it back into the signed payload only (ADR-0067).
		stored, masked := detachMasked(in)
		if len(masked) > 0 {
			if sizeInput == nil {
				sizeInput = body // the signed size is the expanded input's
			}
			if body, err = json.Marshal(stored); err != nil {
				return nil, err
			}
			sp.inserted = func(ctx context.Context, tx pgx.Tx, jobID uuid.UUID, _ time.Time) error {
				return putMasked(ctx, tx, jobID, masked)
			}
		}
		sp.input, sp.sizeInput, sp.details = body, sizeInput, changeAudit(in, why, protected, t.name)
		if maskedBack {
			sp.details["steppedUp"] = true
		}
		if imp != nil {
			sp.auditAction, sp.details = "registry.import", imp.details(t.name, in, protected)
		}
		return ts, nil
	})
	if err != nil {
		return nil, err
	}
	if len(job.Runs) != 1 {
		return nil, fmt.Errorf("jobs: a registry change has %d runs", len(job.Runs))
	}
	return &RegistryChangeRun{JobID: job.ID, RunID: job.Runs[0].ID, Items: len(input.Items), Protected: protected, ExpiresAt: job.ExpiresAt}, nil
}

// undoItems builds the items that put back what a change did, from its
// stored result: the items that were made and not already put back by the
// run itself (an import that failed), last first. Each expects the state the
// change left, unless anyway; a masked value's data is a reference that the
// delivery expands.
func undoItems(inp agentproto.RegistryInput, res *agentproto.RegistryResult, anyway bool) ([]agentproto.RegItem, error) {
	backups := map[int]agentproto.RegBackup{}
	for _, b := range res.Backups {
		backups[b.I] = b
	}
	rolledBack := map[int]bool{}
	for _, r := range res.Rollbacks {
		if r.OK {
			rolledBack[r.I] = true
		}
	}
	var out []agentproto.RegItem
	for _, o := range res.Outcomes {
		if !o.OK || o.Code == agentproto.OutUnchanged || rolledBack[o.I] || o.I < 0 || o.I >= len(inp.Items) {
			continue // nothing was made, or it is already put back
		}
		u, err := agentproto.InverseItem(inp.Items[o.I], backups[o.I], o.After, anyway)
		if err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	if len(out) == 0 {
		return nil, errors.New("the change made nothing to put back")
	}
	slices.Reverse(out)
	return out, nil
}

// CreateRegistryUndo puts back what a finished change did, from its backup:
// one change that expects the state the change left (or, with anyway, none).
// It needs registry.edit and job.view_sensitive at the device's site, and the
// change's result must still be kept.
func (s *Service) CreateRegistryUndo(ctx context.Context, c access.Caller, runID uuid.UUID, anyway bool, confirmName string) (*RegistryChangeRun, error) {
	var (
		device, org, site uuid.UUID
		kind              string
	)
	if err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT r.device_id, r.organization_id, r.site_id, j.kind FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE r.id = $1`, runID).
			Scan(&device, &org, &site, &kind)
	}); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, apperr.NotFound()
		}
		return nil, err
	}
	if kind != KindRegistryChange {
		return nil, apperr.Invalid("runId", "That run is not a registry change.")
	}
	if !c.Can(rbac.PermRegistryEdit, rbac.Site(org, site)) || !c.Can(rbac.PermJobViewSensitive, rbac.Site(org, site)) {
		return nil, apperr.Forbidden()
	}
	// The backup is read as the caller reads a result: with registry.view and
	// job.view_sensitive, and recorded as registry.change_view.
	view, res, err := s.readRegistry(ctx, c, runID, "", nil)
	if err != nil {
		var ae *apperr.Error
		if errors.As(err, &ae) && ae.Code == "result_removed" {
			return nil, apperr.Conflict("undo_unavailable", "This change's data is no longer kept, so it cannot be undone.")
		}
		return nil, err
	}
	if res == nil || view.State == "unknown" {
		return nil, apperr.Conflict("undo_unavailable", "This change has no result to undo from.")
	}
	var rawInput []byte
	var undone bool
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `SELECT job_input FROM easyrmm_job_run_input_system($1)`, runID).Scan(&rawInput); err != nil {
			return err
		}
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM registry_changes WHERE undoes_run_id = $1 AND ok)`, runID).Scan(&undone)
	}); err != nil || len(rawInput) == 0 {
		if err == nil || errors.Is(err, pgx.ErrNoRows) {
			return nil, apperr.Conflict("undo_unavailable", "This change's data is no longer kept, so it cannot be undone.")
		}
		return nil, err
	}
	if undone && !anyway {
		return nil, apperr.Conflict("already_undone", "This change was already undone.")
	}
	var inp agentproto.RegistryInput
	if err := json.Unmarshal(rawInput, &inp); err != nil {
		return nil, fmt.Errorf("jobs: a stored change input does not decode: %w", err)
	}
	items, err := undoItems(inp, res, anyway)
	if err != nil {
		return nil, apperr.Conflict("undo_unavailable", "This change cannot be undone: "+err.Error()+".")
	}
	input := agentproto.RegistryInput{V: agentproto.RegistryWriteVersion, Op: agentproto.RegOpChange, Hive: inp.Hive, View: inp.View, Path: []string{},
		Items: items, Rules: registryrules.Version, Undoes: runID.String()}
	if err := input.Check(); err != nil {
		return nil, apperr.Conflict("undo_unavailable", "This change cannot be undone: "+strings.TrimPrefix(err.Error(), "agentproto: the registry input is not valid: ")+".")
	}
	var sizeInput []byte
	if hasMaskedRefs(input) {
		raw, err := json.Marshal(input)
		if err != nil {
			return nil, err
		}
		if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			var xerr error
			sizeInput, xerr = expandMasked(ctx, tx, raw)
			return xerr
		}); err != nil {
			if errors.Is(err, errMaskedGone) {
				return nil, apperr.Conflict("undo_unavailable", "This change cannot be undone: a masked value's data is no longer kept.")
			}
			return nil, err
		}
	}
	return s.createChange(ctx, c, device, input, confirmName, nil, sizeInput)
}

// RegistryChangeRow is one item of the device's Changes list.
type RegistryChangeRow struct {
	ID         uuid.UUID `json:"id"`
	RunID      uuid.UUID `json:"runId"`
	JobID      uuid.UUID `json:"jobId"`
	Item       int       `json:"item"`
	Hive       string    `json:"hive"`
	View       string    `json:"view"`
	Path       []string  `json:"path"`
	ValueName  *string   `json:"valueName,omitempty"`
	Action     string    `json:"action"`
	OK         bool      `json:"ok"`
	Code       string    `json:"code"`
	Message    string    `json:"message,omitempty"`
	BeforeType *int      `json:"beforeType,omitempty"`
	BeforeSize *int      `json:"beforeSize,omitempty"`
	AfterType  *int      `json:"afterType,omitempty"`
	AfterSize  *int      `json:"afterSize,omitempty"`
	Protected  bool      `json:"protected"`
	// UndoesRunID is set for a change that undoes another.
	UndoesRunID *uuid.UUID `json:"undoesRunId,omitempty"`
	By          string     `json:"by"`
	At          time.Time  `json:"at"`
	// CanUndo: the change was made, its data is still kept, and nothing
	// undid it. A caller without registry.edit never sees it true.
	CanUndo bool `json:"canUndo"`
	Undone  bool `json:"undone"`
	// DataKept: the change's result (its backups) and input are still kept, so
	// that its data can be read and, for a holder of the permissions, removed.
	DataKept bool `json:"dataKept"`
}

// ListRegistryChanges lists a device's changes, newest first, for a holder of
// registry.view at its site.
func (s *Service) ListRegistryChanges(ctx context.Context, c access.Caller, device uuid.UUID, limit int) ([]RegistryChangeRow, error) {
	if limit <= 0 || limit > 200 {
		limit = 100
	}
	var org, site uuid.UUID
	out := []RegistryChangeRow{}
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, device).Scan(&org, &site); err != nil {
			return err
		}
		if !c.Can(rbac.PermRegistryView, rbac.Site(org, site)) {
			return apperr.Forbidden()
		}
		rows, err := tx.Query(ctx, `SELECT g.id, g.run_id, g.job_id, g.item_index, g.hive, g.view, g.path, g.value_name, g.action, g.ok, g.code, g.message,
				g.before_type, g.before_size, g.after_type, g.after_size, g.protected, g.undoes_run_id, g.created_by_label, g.created_at,
				r.result_stored_at IS NOT NULL AND r.result_removed_at IS NULL,
				EXISTS (SELECT 1 FROM registry_changes u WHERE u.undoes_run_id = g.run_id AND u.ok)
			FROM registry_changes g JOIN job_runs r ON r.id = g.run_id
			WHERE g.device_id = $1 ORDER BY g.created_at DESC, g.run_id, g.item_index LIMIT $2`, device, limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		canEdit := c.Can(rbac.PermRegistryEdit, rbac.Site(org, site)) && c.Can(rbac.PermJobViewSensitive, rbac.Site(org, site))
		for rows.Next() {
			var g RegistryChangeRow
			var kept bool
			if err := rows.Scan(&g.ID, &g.RunID, &g.JobID, &g.Item, &g.Hive, &g.View, &g.Path, &g.ValueName, &g.Action, &g.OK, &g.Code, &g.Message,
				&g.BeforeType, &g.BeforeSize, &g.AfterType, &g.AfterSize, &g.Protected, &g.UndoesRunID, &g.By, &g.At, &kept, &g.Undone); err != nil {
				return err
			}
			g.DataKept = kept
			g.CanUndo = canEdit && g.OK && g.Code != agentproto.OutUnchanged && kept && !g.Undone
			out = append(out, g)
		}
		return rows.Err()
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return out, err
}

// itemName is the value name of an item, "" for a key or the default value.
func itemName(it agentproto.RegItem) *string { return it.Name }

// maskChange drops the data of every masked value in a change result that the
// agent left in, whatever it says: a backup, a value after a change, a
// restored subtree. The server's rules are the ones that hold.
func maskChange(inp agentproto.RegistryInput, res *agentproto.RegistryResult) {
	for i := range res.Backups {
		b := &res.Backups[i]
		if b.Name != nil && b.Existed && registryrules.IsMasked(*b.Name, b.Type) {
			b.Masked, b.Data = true, ""
		}
		for k := range b.Tree {
			for v := range b.Tree[k].Values {
				tv := &b.Tree[k].Values[v]
				if tv.Masked || registryrules.IsMasked(tv.Name, tv.Type) {
					tv.Masked, tv.Data = true, ""
				}
			}
		}
	}
	for i := range res.Outcomes {
		o := &res.Outcomes[i]
		if o.After == nil || o.I < 0 || o.I >= len(inp.Items) {
			continue
		}
		if n := itemName(inp.Items[o.I]); n != nil && o.After.Existed && registryrules.IsMasked(*n, o.After.Type) {
			o.After.Masked, o.After.Data, o.After.SHA256 = true, "", ""
		}
	}
	if p := res.Prep; p != nil && p.Masked {
		p.SHA256 = ""
	}
}

// checkChangeResult checks a change or prepare result against its input.
func checkChangeResult(in agentproto.RegistryInput, res *agentproto.RegistryResult) error {
	if len(res.Subkeys)+len(res.Values)+len(res.Matches)+len(res.XKeys) > 0 || res.Key != nil {
		return errors.New("it holds lines a write does not")
	}
	if in.Op == agentproto.RegOpPrepare {
		if len(res.Backups)+len(res.Outcomes)+len(res.Rollbacks) > 0 {
			return errors.New("a prepare makes no change")
		}
		return nil
	}
	if res.Prep != nil {
		return errors.New("a change holds no prepare line")
	}
	seen := map[int]bool{}
	for _, o := range res.Outcomes {
		if o.I < 0 || o.I >= len(in.Items) || seen[o.I] {
			return errors.New("an outcome is for no item, or for one twice")
		}
		seen[o.I] = true
	}
	backed := map[int]bool{}
	for _, b := range res.Backups {
		if b.I < 0 || b.I >= len(in.Items) || backed[b.I] {
			return errors.New("a backup is for no item, or for one twice")
		}
		it := in.Items[b.I]
		if b.Action != it.Action || !equalPath(b.Path, it.Path) {
			return errors.New("a backup is for another action or path")
		}
		backed[b.I] = true
	}
	made := map[int]bool{}
	for _, o := range res.Outcomes {
		if o.OK && o.Code != agentproto.OutUnchanged && !backed[o.I] {
			return errors.New("an item was changed with no backup")
		}
		made[o.I] = o.OK && o.Code != agentproto.OutUnchanged
	}
	if len(res.Rollbacks) > 0 && !in.StopOnError {
		return errors.New("a change that does not stop on error puts nothing back")
	}
	rolled := map[int]bool{}
	for _, r := range res.Rollbacks {
		if !made[r.I] || rolled[r.I] {
			return errors.New("a rollback is for an item that was not made, or for one twice")
		}
		rolled[r.I] = true
	}
	return nil
}

// storeChange keeps what a finished change did: one row per outcome, and the
// record with the types, sizes and numbers before and after (and string data
// on protected paths, never for masked names).
func (s *Service) storeChange(ctx context.Context, tx pgx.Tx, run uuid.UUID, inp agentproto.RegistryInput, res *agentproto.RegistryResult) error {
	var org, site, device, job uuid.UUID
	var name, asker string
	var by *uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT r.organization_id, r.site_id, r.device_id, r.job_id, d.name, j.created_by, j.created_by_label
		FROM job_runs r JOIN jobs j ON j.id = r.job_id JOIN devices d ON d.id = r.device_id WHERE r.id = $1`, run).
		Scan(&org, &site, &device, &job, &name, &by, &asker); err != nil {
		return err
	}
	backups := map[int]agentproto.RegBackup{}
	for _, b := range res.Backups {
		backups[b.I] = b
	}
	rolledBack, rollbackFailed := map[int]bool{}, map[int]string{}
	for _, r := range res.Rollbacks {
		if r.OK {
			rolledBack[r.I] = true
		} else {
			rollbackFailed[r.I] = r.Message
		}
	}
	var undoes *uuid.UUID
	if u, err := uuid.Parse(inp.Undoes); err == nil {
		undoes = &u
	}
	why := protectedWhy(inp)
	audited := make([]map[string]any, 0, 20)
	made, failed := 0, 0
	for _, o := range res.Outcomes {
		it, b := inp.Items[o.I], backups[o.I]
		var bt, bs, at, as *int
		var existed *bool
		if _, ok := backups[o.I]; ok {
			e := b.Existed
			existed = &e
			if b.Existed && (it.Action == agentproto.ActSetValue || it.Action == agentproto.ActDeleteValue) {
				t, sz := int(b.Type), b.Size
				bt, bs = &t, &sz
			}
		}
		if o.After != nil && o.After.Existed && (it.Action == agentproto.ActSetValue) {
			t, sz := int(o.After.Type), o.After.Size
			at, as = &t, &sz
		}
		// An item the run put back is not a change that stands: it is shown as
		// rolled back, and Undo is not offered for it.
		ok, code, message := o.OK, o.Code, o.Message
		if rolledBack[o.I] {
			ok, code, message = false, agentproto.OutRolledBack, "It was made, then put back because a later item was not made."
		} else if m, failed := rollbackFailed[o.I]; failed {
			message = strings.TrimSpace(message + " " + m)
		}
		if _, err := tx.Exec(ctx, `INSERT INTO registry_changes (organization_id, site_id, device_id, job_id, run_id, item_index, hive, view, path, value_name,
				action, ok, code, message, existed_before, before_type, before_size, after_type, after_size, protected, undoes_run_id, created_by, created_by_label)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19, $20, $21, $22, $23)
			ON CONFLICT (run_id, item_index) DO NOTHING`,
			org, site, device, job, run, o.I, inp.Hive, inp.View, it.Path, it.Name, it.Action, ok, truncateRunes(code, 32), truncateRunes(message, 1000),
			existed, bt, bs, at, as, why[o.I] != "", undoes, by, truncateRunes(asker, 320)); err != nil {
			return err
		}
		if ok {
			made++
		} else {
			failed++
		}
		if len(audited) < 20 {
			m := map[string]any{"item": o.I, "action": it.Action, "path": cutRunes(strings.Join(it.Path, `\`), registryrules.MaxPathChars),
				"outcome": code, "ok": ok}
			if it.Name != nil {
				m["valueName"] = cutRunes(*it.Name, 1024)
			}
			text := why[o.I] != ""
			if b.Existed && b.Name != nil {
				if raw, err := base64.StdEncoding.DecodeString(b.Data); err == nil && !b.Masked {
					m["before"] = valueSummary(*b.Name, b.Type, raw, text)
				} else if b.Masked {
					m["before"] = map[string]any{"type": b.Type, "size": b.Size, "masked": true}
				}
			}
			if o.After != nil && o.After.Existed && it.Name != nil {
				if raw, err := base64.StdEncoding.DecodeString(o.After.Data); err == nil && !o.After.Masked {
					m["after"] = valueSummary(*it.Name, o.After.Type, raw, text)
				} else if o.After.Masked {
					m["after"] = map[string]any{"type": o.After.Type, "size": o.After.Size, "masked": true}
				}
			}
			if why[o.I] != "" {
				m["protected"] = true
			}
			audited = append(audited, m)
		}
	}
	outcome := audit.Success
	if failed > 0 {
		outcome = audit.Failure
	}
	d := map[string]any{"device": name, "askedBy": asker, "hive": inp.Hive, "view": inp.View, "items": audited, "made": made, "notMade": failed}
	if inp.Undoes != "" {
		d["undoes"] = inp.Undoes
	}
	return s.audit.Write(ctx, tx, audit.Event{
		Actor: audit.SystemActor("registry"), Action: "registry.change_result", Outcome: outcome,
		OrganizationID: org, SiteID: site, DeviceID: device, TargetType: "job_run", TargetID: run.String(), Details: d,
	})
}

// checkPreviewResult checks a preview result against its input: at most one
// line for each item, each of a known state, and nothing a preview does not
// hold.
func checkPreviewResult(in agentproto.RegistryInput, res *agentproto.RegistryResult) error {
	if len(res.Subkeys)+len(res.Values)+len(res.Matches)+len(res.XKeys)+len(res.Backups)+len(res.Outcomes)+len(res.Rollbacks) > 0 || res.Key != nil || res.Prep != nil {
		return errors.New("it holds lines a preview does not")
	}
	seen := map[int]bool{}
	for _, d := range res.Diffs {
		if d.I < 0 || d.I >= len(in.Preview) || seen[d.I] {
			return errors.New("a line is for no item, or for one twice")
		}
		seen[d.I] = true
		switch d.State {
		case agentproto.DiffAdded, agentproto.DiffChanged, agentproto.DiffDeleted, agentproto.DiffUnchanged, agentproto.DiffUnknown, agentproto.DiffRefused:
		default:
			return errors.New("a line has a state that is not known")
		}
	}
	return nil
}
