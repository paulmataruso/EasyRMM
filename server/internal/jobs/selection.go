package jobs

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Job targets chosen by organization, site or device group (ADR-0064,
// Targets). A selection is resolved in the job's transaction into the devices
// the caller can see and the job can run on; the others are left out and
// counted, with the reason. The caller confirms the number that will run, and
// the job is refused if the selection resolves to another number.

// Selection kinds.
const (
	SelOrganization = "organization"
	SelSite         = "site"
	SelGroup        = "group"
	// SelTag is the devices of an organization (the ID) that carry a tag.
	SelTag = "tag"
)

// Why a device is left out of a selection.
const (
	leftPermission = "permission"
	leftOutside    = "outside"
	leftNoAgent    = "no_agent"
	leftPlatform   = "platform"
	leftUnreported = "unreported"
	leftOldAgent   = "old_agent"
	leftQuick      = "quick_assist"
	leftDevScope   = "dev_scope"
)

// Selection names the organization, site or device group a job is for.
type Selection struct {
	Kind string    `json:"kind"`
	ID   uuid.UUID `json:"id"`
	// Tag is the tag of a tag selection, whose ID is the organization.
	Tag string `json:"tag,omitempty"`
}

// LeftOut is a number of devices a selection leaves out, for one reason (and,
// for a missing permission, one site).
type LeftOut struct {
	Reason string `json:"reason"`
	Count  int    `json:"count"`
	Site   string `json:"site,omitempty"`
	Text   string `json:"text"`
}

// TargetCounts is what a selection resolves to, shown before running.
type TargetCounts struct {
	Kind     string    `json:"kind"`
	ID       uuid.UUID `json:"id"`
	Tag      string    `json:"tag,omitempty"`
	Label    string    `json:"label"`
	Selected int       `json:"selected"`
	WillRun  int       `json:"willRun"`
	LeftOut  []LeftOut `json:"leftOut"`
	// Summary is the counts in a sentence, as the dialog shows them.
	Summary string `json:"summary"`
}

// JobSelection is the selection a job was made from, kept with the job.
type JobSelection struct {
	Kind   string       `json:"kind"`
	ID     uuid.UUID    `json:"id"`
	Tag    string       `json:"tag,omitempty"`
	Label  string       `json:"label"`
	Counts TargetCounts `json:"counts"`
}

// refusal is why the rule leaves a device out, or "" when it can run there.
func (r rule) refusal(c access.Caller, t target) string {
	switch {
	case !c.Can(r.perm, rbac.Site(t.org, t.site)):
		return leftPermission
	case !covers(r.org, r.site, t.org, t.site):
		return leftOutside
	case !t.enrolled:
		return leftNoAgent
	case !slices.Contains(r.platforms, t.platform):
		return leftPlatform
	case len(r.requires) > 0 && t.accepts == nil:
		return leftUnreported
	case !containsAll(t.accepts, r.requires):
		return leftOldAgent
	}
	return ""
}

func (s Selection) valid() error {
	if s.ID == uuid.Nil || !slices.Contains([]string{SelOrganization, SelSite, SelGroup, SelTag}, s.Kind) {
		return apperr.Invalid("selection", "Choose an organization, a site, a device group or a tag.")
	}
	if n := len([]rune(s.Tag)); (s.Kind == SelTag) != (n > 0) || n > 64 {
		return apperr.Invalid("selection", "Name one tag of at most 64 characters, for a tag selection only.")
	}
	return nil
}

// label reads the selection's name, or finds it does not exist or is not
// visible.
func (s Selection) label(ctx context.Context, tx pgx.Tx) (string, error) {
	q := map[string]string{
		SelOrganization: `SELECT 'Organization ' || name FROM organizations WHERE id = $1`,
		SelSite:         `SELECT 'Site ' || name FROM sites WHERE id = $1`,
		SelGroup:        `SELECT 'Group ' || name FROM device_groups WHERE id = $1`,
		SelTag:          `SELECT 'Tag ' || $2::text || ' in ' || name FROM organizations WHERE id = $1`,
	}[s.Kind]
	args := []any{s.ID}
	if s.Kind == SelTag {
		args = append(args, s.Tag)
	}
	var label string
	err := tx.QueryRow(ctx, q, args...).Scan(&label)
	if errors.Is(err, pgx.ErrNoRows) {
		what := map[string]string{SelOrganization: "organization", SelSite: "site", SelGroup: "device group", SelTag: "organization"}[s.Kind]
		return "", apperr.Invalid("selection", "That "+what+" does not exist or you cannot see it.")
	}
	return label, err
}

// resolveSelection finds the devices of a selection the caller sees, leaves
// out those the rule refuses (counting them), and returns the rest.
func (s *Service) resolveSelection(ctx context.Context, tx pgx.Tx, c access.Caller, sel Selection, r rule) ([]target, *TargetCounts, error) {
	ts, counts, _, err := s.resolveDevices(ctx, tx, c, sel, r)
	return ts, counts, err
}

// PreviewDevice is one device of a selection and what the job does with it: it runs there, or it is left out for a
// reason (Why, in words that follow the name: "has no agent").
type PreviewDevice struct {
	ID      uuid.UUID `json:"id"`
	Name    string    `json:"name"`
	Site    string    `json:"site"`
	WillRun bool      `json:"willRun"`
	Reason  string    `json:"reason,omitempty"`
	Why     string    `json:"why,omitempty"`
}

// MaxPreviewDevices bounds the per-device list of a preview.
const MaxPreviewDevices = 1000

// resolveDevices is resolveSelection with the answer for each device, for the preview's list.
func (s *Service) resolveDevices(ctx context.Context, tx pgx.Tx, c access.Caller, sel Selection, r rule) ([]target, *TargetCounts, []PreviewDevice, error) {
	if err := sel.valid(); err != nil {
		return nil, nil, nil, err
	}
	label, err := sel.label(ctx, tx)
	if err != nil {
		return nil, nil, nil, err
	}
	where, args := map[string]string{SelOrganization: "d.organization_id = $1", SelSite: "d.site_id = $1", SelGroup: "d.device_group_id = $1",
		SelTag: "d.organization_id = $1 AND EXISTS (SELECT 1 FROM device_tags dt WHERE dt.device_id = d.id AND dt.tag = $2)"}[sel.Kind], []any{sel.ID}
	if sel.Kind == SelTag {
		args = append(args, sel.Tag)
	}
	rows, err := tx.Query(ctx, `SELECT d.id, d.organization_id, d.site_id, d.name, d.platform, d.agent_public_key IS NOT NULL, `+acceptsNow+`,
			d.quick_assist, si.name
		FROM devices d JOIN sites si ON si.id = d.site_id WHERE `+where+` ORDER BY lower(d.name), d.id`, args...)
	if err != nil {
		return nil, nil, nil, err
	}
	defer rows.Close()
	counts := &TargetCounts{Kind: sel.Kind, ID: sel.ID, Tag: sel.Tag, Label: label, LeftOut: []LeftOut{}}
	var out []target
	var devs []PreviewDevice
	type key struct{ reason, site string }
	left := map[key]int{}
	var order []key
	for rows.Next() {
		var t target
		var quick bool
		var site string
		if err := rows.Scan(&t.id, &t.org, &t.site, &t.name, &t.platform, &t.enrolled, &t.accepts, &quick, &site); err != nil {
			return nil, nil, nil, err
		}
		if !c.Can(rbac.PermDeviceView, rbac.Site(t.org, t.site)) {
			continue
		}
		counts.Selected++
		reason := r.refusal(c, t)
		switch {
		case reason != "":
		case quick:
			reason = leftQuick
		case !devscope.Allowed(t.org):
			reason = leftDevScope
		}
		if len(devs) < MaxPreviewDevices {
			pd := PreviewDevice{ID: t.id, Name: t.name, Site: site, WillRun: reason == "", Reason: reason}
			if reason != "" {
				pd.Why = strings.TrimPrefix(leftText(reason, 1, site, r), "1 ")
			}
			devs = append(devs, pd)
		}
		if reason == "" {
			out = append(out, t)
			continue
		}
		k := key{reason: reason}
		if reason == leftPermission {
			k.site = site
		}
		if left[k] == 0 {
			order = append(order, k)
		}
		left[k]++
	}
	if err := rows.Err(); err != nil {
		return nil, nil, nil, err
	}
	counts.WillRun = len(out)
	for _, k := range order {
		counts.LeftOut = append(counts.LeftOut, LeftOut{Reason: k.reason, Count: left[k], Site: k.site, Text: leftText(k.reason, left[k], k.site, r)})
	}
	counts.Summary = counts.summary()
	return out, counts, devs, nil
}

// leftText says why n devices are left out.
func leftText(reason string, n int, site string, r rule) string {
	are := pick(n, "is", "are")
	switch reason {
	case leftPermission:
		return fmt.Sprintf("%d %s at %s, where you cannot %s", n, are, site, r.verb)
	case leftOutside:
		return fmt.Sprintf("%d %s outside the script's organization or site", n, are)
	case leftNoAgent:
		return fmt.Sprintf("%d %s no agent", n, pick(n, "has", "have"))
	case leftPlatform:
		os := platformName(r.platforms)
		return fmt.Sprintf("%d %s not %s %s %s", n, are, article(os), os, pick(n, "device", "devices"))
	case leftUnreported:
		return fmt.Sprintf("%d %s an agent that has not said what it can do yet", n, pick(n, "has", "have"))
	case leftOldAgent:
		return fmt.Sprintf("%d %s an agent that cannot %s", n, pick(n, "has", "have"), r.cannotDo())
	case leftQuick:
		return fmt.Sprintf("%d %s Quick Assist %s", n, are, pick(n, "computer", "computers"))
	default:
		return fmt.Sprintf("%d %s in an organization outside the development scope", n, are)
	}
}

// summary is "312 devices: 290 will run it; 8 are ...".
func (t *TargetCounts) summary() string {
	head := fmt.Sprintf("%d %s", t.Selected, pick(t.Selected, "device", "devices"))
	if len(t.LeftOut) == 0 {
		return head + ": all will run it."
	}
	parts := make([]string, len(t.LeftOut))
	for i, l := range t.LeftOut {
		parts[i] = l.Text
	}
	return fmt.Sprintf("%s: %d will run it; %s.", head, t.WillRun, strings.Join(parts, "; "))
}

// confirmed refuses a selection that resolves to another number than the
// person confirmed, or to none, or to more than a job can hold.
func (t *TargetCounts) confirmed(confirm int) error {
	switch {
	case t.WillRun == 0:
		return apperr.Invalid("selection", "No device in this selection can take this job. "+t.Summary)
	case t.WillRun > MaxDevices:
		return apperr.Invalid("selection", fmt.Sprintf("This selection has %d devices; a job runs on at most %d. Choose a site or a group.", t.WillRun, MaxDevices))
	case confirm != t.WillRun:
		return apperr.Conflict("selection_changed", fmt.Sprintf("The selection now resolves to %d %s, not %d. %s", t.WillRun, pick(t.WillRun, "device", "devices"), confirm, t.Summary))
	}
	return nil
}

// useSelection resolves a selection for a job being created: it counts, checks
// what was confirmed, and sets the spec to record the selection.
func (s *Service) useSelection(ctx context.Context, tx pgx.Tx, c access.Caller, sel Selection, confirm int, sp *spec, r rule) ([]target, error) {
	ts, counts, err := s.resolveSelection(ctx, tx, c, sel, r)
	if err != nil {
		return nil, err
	}
	if err := counts.confirmed(confirm); err != nil {
		return nil, err
	}
	sp.selection = &JobSelection{Kind: sel.Kind, ID: sel.ID, Tag: sel.Tag, Label: counts.Label, Counts: *counts}
	return ts, nil
}

func (s *Service) insertSelection(ctx context.Context, tx pgx.Tx, job uuid.UUID, js *JobSelection) error {
	b, err := json.Marshal(js.Counts)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `INSERT INTO job_selections (job_id, kind, target_id, tag, label, counts) VALUES ($1, $2, $3, $4, $5, $6)`,
		job, js.Kind, js.ID, js.Tag, truncateRunes(js.Label, 400), b)
	return err
}

func (s *Service) loadSelection(ctx context.Context, tx pgx.Tx, job uuid.UUID) (*JobSelection, error) {
	var js JobSelection
	var counts []byte
	err := tx.QueryRow(ctx, `SELECT kind, target_id, tag, label, counts FROM job_selections WHERE job_id = $1`, job).Scan(&js.Kind, &js.ID, &js.Tag, &js.Label, &counts)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &js, json.Unmarshal(counts, &js.Counts)
}

// PreviewIn asks what a selection resolves to for a kind of job. For a
// registry change, File is a .reg file (base64) to be imported on every device:
// the answer then says what the file does, and refuses a file that cannot be
// imported. With a File and no Selection (devices chosen one by one) only the
// file is read.
type PreviewIn struct {
	Selection *Selection `json:"selection"`
	// Purpose is "script" (with ScriptID) or "registry".
	Purpose  string    `json:"purpose"`
	ScriptID uuid.UUID `json:"scriptId"`
	File     string    `json:"file,omitempty"`
}

// ImportSummary is what a .reg file does, for a bulk import's dialog.
type ImportSummary struct {
	Hive          string   `json:"hive"`
	Bytes         int      `json:"bytes"`
	Operations    int      `json:"operations"`
	KeysEnsured   int      `json:"keysEnsured"`
	KeysDeleted   int      `json:"keysDeleted"`
	ValuesSet     int      `json:"valuesSet"`
	ValuesDeleted int      `json:"valuesDeleted"`
	Protected     []string `json:"protected"`
}

// TargetPreview is a selection's counts and, for a bulk import, the file's.
type TargetPreview struct {
	*TargetCounts
	Import *ImportSummary `json:"import,omitempty"`
	// Devices is each device the caller sees in the selection, up to MaxPreviewDevices, with what the job does there.
	Devices []PreviewDevice `json:"devices,omitempty"`
}

// PreviewTargets counts a selection before a job is made, without making one.
func (s *Service) PreviewTargets(ctx context.Context, c access.Caller, in PreviewIn) (*TargetPreview, error) {
	out := &TargetPreview{}
	if in.File != "" {
		if in.Purpose != "registry" {
			return nil, apperr.Invalid("file", "A .reg file is for a registry change.")
		}
		sum, err := summarizeImport(in.File)
		if err != nil {
			return nil, err
		}
		out.Import = sum
	}
	if in.Selection == nil {
		if in.File == "" {
			return nil, apperr.Invalid("selection", "Choose an organization, a site or a device group.")
		}
		return out, nil
	}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var r rule
		switch in.Purpose {
		case "script":
			sc, err := s.getScript(ctx, tx, c, in.ScriptID, false)
			if errors.Is(err, apperr.ErrNotFound) {
				return apperr.Invalid("scriptId", "That script does not exist or you cannot read it.")
			}
			if err != nil {
				return err
			}
			r = scriptRule(sc)
		case "registry":
			r = registryChangeRule()
		default:
			return apperr.Invalid("purpose", "Say what the job is for: script or registry.")
		}
		_, counts, devs, err := s.resolveDevices(ctx, tx, c, *in.Selection, r)
		out.TargetCounts = counts
		out.Devices = devs
		return err
	})
	return out, err
}

// summarizeImport reads a .reg file for a bulk import: what it does, and the
// refusals a device would give.
func summarizeImport(file string) (*ImportSummary, error) {
	plan, input, size, err := importInput(RegistryImportInput{File: file})
	if err != nil {
		return nil, err
	}
	if r := input.Refused(); r != nil {
		return nil, apperr.Invalid("file", "The file names a key EasyRMM refuses: "+r.Rule+". The registry editor never changes it.")
	}
	sum := &ImportSummary{Hive: plan.Hive, Bytes: size, Operations: len(plan.Items), KeysEnsured: plan.KeysEnsured, KeysDeleted: plan.KeysDeleted,
		ValuesSet: plan.ValuesSet, ValuesDeleted: plan.ValuesDeleted, Protected: []string{}}
	for _, w := range protectedWhy(input) {
		if w != "" && !slices.Contains(sum.Protected, w) {
			sum.Protected = append(sum.Protected, w)
		}
	}
	return sum, nil
}

func scriptRule(sc *Script) rule {
	org, site := sc.level()
	return rule{
		perm: rbac.PermScriptRun, verb: "run scripts", org: org, site: site,
		platforms: agentproto.ShellPlatforms(sc.Shell), runsOn: shellName(sc.Shell) + " scripts run on",
		requires: agentproto.ShellRequires(sc.Shell), what: shellName(sc.Shell) + " scripts",
	}
}

// ResolveScriptSelection resolves a saved selection for a library script, as the caller sees it now: the devices
// that can run it and what the selection holds. A scheduled task calls it at each run (ADR-0064, Targets), and holds
// the run when it resolves to more devices than were confirmed.
func (s *Service) ResolveScriptSelection(ctx context.Context, c access.Caller, scriptID uuid.UUID, sel Selection) (ids []uuid.UUID, counts *TargetCounts, err error) {
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		sc, err := s.getScript(ctx, tx, c, scriptID, false)
		if err != nil {
			return err
		}
		ts, cs, err := s.resolveSelection(ctx, tx, c, sel, scriptRule(sc))
		if err != nil {
			return err
		}
		counts = cs
		for _, t := range ts {
			ids = append(ids, t.id)
		}
		return nil
	})
	return ids, counts, err
}

// Widened says a resolved selection holds more devices than were confirmed: it is never run silently, but held
// with selection_changed (ADR-0064). A selection that shrank runs on what is left.
func (t *TargetCounts) Widened(confirmed int) error {
	if t.WillRun > confirmed {
		return apperr.Conflict("selection_changed", fmt.Sprintf("The selection now resolves to %d %s, not the %d confirmed. %s", t.WillRun, pick(t.WillRun, "device", "devices"), confirmed, t.Summary))
	}
	return nil
}

// CheckConfirmed refuses a resolved selection that holds none, too many, or another number than was confirmed.
func (t *TargetCounts) CheckConfirmed(confirm int) error { return t.confirmed(confirm) }

// CheckConfirmedInBatches is CheckConfirmed for a scheduled task, which splits what it resolves into jobs of at most
// MaxDevices under the one confirmed number: more than a job holds is allowed.
func (t *TargetCounts) CheckConfirmedInBatches(confirm int) error {
	if t.WillRun > MaxDevices && confirm == t.WillRun {
		return nil
	}
	return t.confirmed(confirm)
}
