package winutil

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// AuditAction is the record each run writes.
const AuditAction = "device.winutil"

// Timeouts, in seconds: a check reads; an apply may install features or repair the system.
const (
	checkTimeout = 900
	applyTimeout = 3 * 3600
)

// MaxApps bounds the applications of one install request.
const MaxApps = 25

// Service runs WinUtil items on devices and keeps what they left.
type Service struct {
	db   *database.DB
	jobs *jobs.Service
	cat  *Catalog
	now  func() time.Time
}

// New returns a Service and registers it to read the results of winutil jobs.
func New(db *database.DB, js *jobs.Service, cat *Catalog) *Service {
	s := &Service{db: db, jobs: js, cat: cat, now: time.Now}
	js.RegisterNative(jobs.KindWinUtil, s.record)
	return s
}

// Catalog is the pinned catalog the console is drawn from.
func (s *Service) Catalog() *Catalog { return s.cat }

// IsServer says a device's operating system is a Windows Server.
func IsServer(osDescription string) bool {
	return strings.Contains(strings.ToLower(osDescription), "windows server")
}

// ItemState is what the last run left of an item on a computer.
type ItemState struct {
	Key        string    `json:"key"`
	State      string    `json:"state"`
	Choice     string    `json:"choice,omitempty"`
	Applied    bool      `json:"applied"`
	LastAction string    `json:"lastAction"`
	Message    string    `json:"message,omitempty"`
	Catalog    string    `json:"catalog"`
	UpdatedAt  time.Time `json:"updatedAt"`
}

// DeviceState is the console's view of one computer.
type DeviceState struct {
	Catalog string `json:"catalog"`
	Server  bool   `json:"server"`
	// Busy says a WinUtil run is open on the computer: one change at a time.
	Busy  bool        `json:"busy"`
	Items []ItemState `json:"items"`
}

// State reads what is known of a computer's items. It needs device.view.
func (s *Service) State(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*DeviceState, error) {
	d, err := s.windowsDevice(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	out := &DeviceState{Catalog: s.cat.Upstream.Tag, Server: IsServer(d.OSDescription), Items: []ItemState{}}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT item_key, state, choice, applied, last_action, message, catalog_tag, updated_at
			FROM device_winutil_items WHERE device_id = $1 ORDER BY item_key`, deviceID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var it ItemState
			if err := rows.Scan(&it.Key, &it.State, &it.Choice, &it.Applied, &it.LastAction, &it.Message, &it.Catalog, &it.UpdatedAt); err != nil {
				return err
			}
			out.Items = append(out.Items, it)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		return tx.QueryRow(ctx, openRunSQL, deviceID, jobs.KindWinUtil).Scan(&out.Busy)
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

const openRunSQL = `SELECT EXISTS (SELECT 1 FROM job_runs r JOIN jobs j ON j.id = r.job_id
	WHERE r.device_id = $1 AND j.kind = $2 AND r.status IN ('queued', 'sent', 'running') AND r.cancel_requested_at IS NULL)`

func (s *Service) windowsDevice(ctx context.Context, c access.Caller, id uuid.UUID) (*devices.Device, error) {
	d, err := devices.Lookup(ctx, s.db, c, id)
	if err != nil {
		return nil, err
	}
	if d.Platform != "windows" {
		return nil, apperr.Invalid("deviceId", "WinUtil items are for Windows computers; this is not one.")
	}
	return d, nil
}

// Confirmation is the person's agreement to a change.
type Confirmation struct {
	Agreed bool `json:"agreed"`
	// Typed is the computer's name as the person typed it; an item that can leave the computer without something it relies on
	// (Edge, OneDrive, BitLocker, Copilot) needs it.
	Typed string `json:"typed,omitempty"`
}

// RunInput asks for an apply, an undo or a check of items on one computer.
type RunInput struct {
	Action       string       `json:"action"`
	Items        []Selection  `json:"items"`
	RestorePoint bool         `json:"restorePoint"`
	Confirm      Confirmation `json:"confirm"`
}

// payload is what the job keeps for the result's reader.
type payload struct {
	Action  string   `json:"action"`
	Catalog string   `json:"catalog"`
	Keys    []string `json:"keys"`
}

// Run starts a WinUtil job on one Windows computer. It needs winutil.run at the computer's site; an apply or an undo needs
// the person's agreement, and the computer's name for the items that can break something. Items are copied out of the pinned
// catalog: the request carries keys.
func (s *Service) Run(ctx context.Context, c access.Caller, deviceID uuid.UUID, in RunInput) (*jobs.Job, error) {
	d, err := s.windowsDevice(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermWinUtilRun, rbac.Site(d.OrganizationID, d.SiteID)) {
		return nil, apperr.Forbidden()
	}
	if in.Action != ActionCheck && !devscope.Allowed(d.OrganizationID) {
		return nil, apperr.Invalid("deviceId", d.Name+" is in an organization that is outside the development scope, where changes are not made.")
	}
	if d.Agent == nil {
		return nil, apperr.Invalid("deviceId", d.Name+" has no EasyRMM agent.")
	}
	server := IsServer(d.OSDescription)
	if in.Action == ActionUndo {
		saved, err := s.savedFor(ctx, c, deviceID, in.Items)
		if err != nil {
			return nil, err
		}
		for i := range in.Items {
			in.Items[i].Saved = saved[in.Items[i].Key]
		}
	}
	req, err := s.cat.BuildRequest(in.Action, in.Items, in.RestorePoint, server)
	if err != nil {
		return nil, err
	}
	if in.Action != ActionCheck {
		if err := s.confirm(req, d.Name, in); err != nil {
			return nil, err
		}
	}
	busy, err := s.busy(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if busy {
		return nil, apperr.Conflict("winutil_busy", "Another WinUtil run is open on "+d.Name+". Wait for it to end, or cancel it.")
	}
	body, err := req.Script()
	if err != nil {
		return nil, err
	}
	keys := req.Keys()
	pl, err := json.Marshal(payload{Action: in.Action, Catalog: s.cat.Upstream.Tag, Keys: keys})
	if err != nil {
		return nil, err
	}
	timeout := applyTimeout
	if in.Action == ActionCheck {
		timeout = checkTimeout
	}
	sum := sha256.Sum256([]byte(body))
	return s.jobs.CreateNativeJob(ctx, c, deviceID, jobs.NativeJob{
		Kind: jobs.KindWinUtil, Name: req.Label(s.cat), Shell: agentproto.ShellPowerShell, Body: body, Args: []string{},
		Timeout: timeout, Payload: pl, Perm: rbac.PermWinUtilRun, Verb: "change settings with WinUtil", Platform: "windows",
		AuditAction: AuditAction,
		Details: map[string]any{
			"action": in.Action, "catalog": s.cat.Upstream.Tag, "commit": s.cat.Upstream.Commit, "items": keys,
			"restorePoint": in.RestorePoint, "requestSha256": hex.EncodeToString(sum[:]),
		},
	})
}

// confirm holds an apply or undo to the person's agreement and, for the items that can break something, one computer and its
// name typed.
func (s *Service) confirm(req *Request, deviceName string, in RunInput) error {
	f := apperr.Fields{}
	f.Check(in.Confirm.Agreed, "confirm.agreed", "Confirm that you have read what this change does.")
	for _, k := range req.Keys() {
		if it, ok := s.cat.byKey[k]; ok && it.Dangerous {
			f.Check(strings.EqualFold(strings.TrimSpace(in.Confirm.Typed), deviceName), "confirm.typed",
				it.Label+" can remove something the computer relies on: type the computer's name to confirm.")
			break
		}
	}
	return f.Err()
}

// busy says a WinUtil run is open on the computer.
func (s *Service) busy(ctx context.Context, c access.Caller, id uuid.UUID) (bool, error) {
	var busy bool
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error { return tx.QueryRow(ctx, openRunSQL, id, jobs.KindWinUtil).Scan(&busy) })
	return busy, err
}

// savedFor reads what an apply kept of each item, for the undo.
func (s *Service) savedFor(ctx context.Context, c access.Caller, id uuid.UUID, sel []Selection) (map[string]json.RawMessage, error) {
	keys := make([]string, 0, len(sel))
	for _, x := range sel {
		keys = append(keys, x.Key)
	}
	out := map[string]json.RawMessage{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT item_key, saved FROM device_winutil_items WHERE device_id = $1 AND item_key = ANY ($2) AND saved IS NOT NULL`, id, keys)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var k string
			var raw []byte
			if err := rows.Scan(&k, &raw); err != nil {
				return err
			}
			out[k] = raw
		}
		return rows.Err()
	})
	return out, err
}

// AppsInput asks for applications of the catalog's list to be installed.
type AppsInput struct {
	// Manager is winget or chocolatey: the package manager the computer uses.
	Manager string   `json:"manager"`
	Apps    []string `json:"apps"`
}

// InstallApps installs applications through the package jobs of the Software tab (ADR-0028): one software job for each
// application, with the package id upstream's list gives for the manager. It needs software.manage, as any package does.
func (s *Service) InstallApps(ctx context.Context, c access.Caller, deviceID uuid.UUID, in AppsInput) ([]*jobs.Job, error) {
	f := apperr.Fields{}
	f.Check(in.Manager == jobs.ManagerWinget || in.Manager == jobs.ManagerChocolatey, "manager", "Choose winget or Chocolatey.")
	f.Check(len(in.Apps) > 0 && len(in.Apps) <= MaxApps, "apps", "Choose between one and 25 applications.")
	if err := f.Err(); err != nil {
		return nil, err
	}
	if _, err := s.windowsDevice(ctx, c, deviceID); err != nil {
		return nil, err
	}
	ids := make([]string, 0, len(in.Apps))
	for _, key := range in.Apps {
		a, ok := s.cat.App(key)
		if !ok {
			return nil, apperr.Invalid("apps", key+" is not an application of the list.")
		}
		id := a.Winget
		if in.Manager == jobs.ManagerChocolatey {
			id = a.Choco
		}
		if id == "" {
			return nil, apperr.Invalid("apps", a.Name+" has no package for "+in.Manager+".")
		}
		for _, one := range strings.Split(id, ";") {
			if !slices.Contains(ids, one) {
				ids = append(ids, one)
			}
		}
	}
	var out []*jobs.Job
	for _, id := range ids {
		j, err := s.jobs.CreateSoftwareJob(ctx, c, jobs.SoftwareInput{
			DeviceIDs: []uuid.UUID{deviceID},
			Software:  jobs.Software{Action: jobs.ActionInstall, Manager: in.Manager, Package: id},
		})
		if err != nil {
			return out, err
		}
		out = append(out, j)
	}
	return out, nil
}

// ---- Results. ------------------------------------------------------------------------------------------------------------

// resultItem is an item of the runner's result.
type resultItem struct {
	Key     string          `json:"key"`
	State   string          `json:"state"`
	Choice  string          `json:"choice"`
	Message string          `json:"message"`
	Saved   json.RawMessage `json:"saved"`
}

type result struct {
	OK      bool         `json:"ok"`
	Action  string       `json:"action"`
	Catalog string       `json:"catalog"`
	Items   []resultItem `json:"items"`
}

// parseResult reads the last result line of the runner's output.
func parseResult(stdout string) (*result, error) {
	lines := strings.Split(strings.TrimRight(stdout, "\r\n \t"), "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		body, ok := strings.CutPrefix(strings.TrimSpace(lines[i]), strings.TrimSpace(ResultPrefix))
		if !ok {
			continue
		}
		var r result
		if err := json.Unmarshal([]byte(strings.TrimSpace(body)), &r); err != nil {
			return nil, errors.New("its result line is not readable")
		}
		return &r, nil
	}
	return nil, errors.New("it did not report a result")
}

var validStates = []string{"on", "off", "mixed", "unknown", "failed"}

// collapse turns a check's probe results (key#choice) into one result for each combo item: the setting that reads as on.
func collapse(items []resultItem) []resultItem {
	var out []resultItem
	byKey := map[string]int{}
	for _, it := range items {
		key, choice, probe := strings.Cut(it.Key, "#")
		if !probe {
			out = append(out, it)
			continue
		}
		i, seen := byKey[key]
		if !seen {
			out = append(out, resultItem{Key: key, State: "mixed"})
			i = len(out) - 1
			byKey[key] = i
		}
		switch it.State {
		case "on":
			out[i].State, out[i].Choice = "on", choice
		case "failed":
			if out[i].State != "on" {
				out[i].State, out[i].Message = "failed", it.Message
			}
		case "unknown":
			if out[i].State == "mixed" {
				out[i].State = "unknown"
			}
		}
	}
	return out
}

// record reads a succeeded winutil run and keeps what it says of each item.
func (s *Service) record(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
	var pl payload
	if err := json.Unmarshal(r.Payload, &pl); err != nil {
		return jobs.RefusedResult("its job carries no readable request")
	}
	res, err := parseResult(r.Stdout)
	if err != nil {
		return jobs.RefusedResult(err.Error())
	}
	if res.Action != pl.Action {
		return jobs.RefusedResult("its result is for another action")
	}
	var org, site uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, r.Device).Scan(&org, &site); err != nil {
		return err
	}
	items := res.Items
	if pl.Action == ActionCheck {
		items = collapse(items)
	}
	for _, it := range items {
		if !slices.Contains(pl.Keys, it.Key) || !slices.Contains(validStates, it.State) {
			return jobs.RefusedResult("its result names an item the request did not")
		}
		if err := s.keep(ctx, tx, r, org, site, pl, it); err != nil {
			return err
		}
	}
	return nil
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return strings.ToValidUTF8(s[:n], "")
}

// keep writes one item's row (see the migration for what each column keeps).
func (s *Service) keep(ctx context.Context, tx pgx.Tx, r jobs.NativeResult, org, site uuid.UUID, pl payload, it resultItem) error {
	msg := truncate(it.Message, 1000)
	saved := []byte(nil)
	if len(it.Saved) > 0 && string(it.Saved) != "null" && len(it.Saved) <= 512<<10 {
		saved = it.Saved
	}
	var err error
	switch pl.Action {
	case ActionApply:
		// The apply that finds the item not applied writes the original values; an apply of an item already applied keeps them.
		// A failed apply that changed something counts as applied, so that undo is offered.
		applied := it.State != "failed" || saved != nil
		_, err = tx.Exec(ctx, `INSERT INTO device_winutil_items (device_id, item_key, organization_id, site_id, state, choice, applied, saved, last_action, catalog_tag, message, job_id, updated_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'apply', $9, $10, $11, $12)
			ON CONFLICT (device_id, item_key) DO UPDATE SET state = EXCLUDED.state, choice = EXCLUDED.choice,
				applied = EXCLUDED.applied OR device_winutil_items.applied,
				saved = CASE WHEN device_winutil_items.applied AND device_winutil_items.saved IS NOT NULL THEN device_winutil_items.saved ELSE EXCLUDED.saved END,
				last_action = 'apply', catalog_tag = EXCLUDED.catalog_tag, message = EXCLUDED.message, job_id = EXCLUDED.job_id, updated_at = EXCLUDED.updated_at`,
			r.Device, it.Key, org, site, it.State, it.Choice, applied, saved, pl.Catalog, msg, r.Job, s.now())
	case ActionUndo:
		undone := it.State != "failed"
		_, err = tx.Exec(ctx, `INSERT INTO device_winutil_items (device_id, item_key, organization_id, site_id, state, choice, applied, saved, last_action, catalog_tag, message, job_id, updated_at)
			VALUES ($1, $2, $3, $4, $5, $6, false, NULL, 'undo', $7, $8, $9, $10)
			ON CONFLICT (device_id, item_key) DO UPDATE SET state = EXCLUDED.state, choice = EXCLUDED.choice,
				applied = CASE WHEN $11 THEN false ELSE device_winutil_items.applied END,
				saved = CASE WHEN $11 THEN NULL ELSE device_winutil_items.saved END,
				last_action = 'undo', catalog_tag = EXCLUDED.catalog_tag, message = EXCLUDED.message, job_id = EXCLUDED.job_id, updated_at = EXCLUDED.updated_at`,
			r.Device, it.Key, org, site, it.State, it.Choice, pl.Catalog, msg, r.Job, s.now(), undone)
	default:
		_, err = tx.Exec(ctx, `INSERT INTO device_winutil_items (device_id, item_key, organization_id, site_id, state, choice, applied, saved, last_action, catalog_tag, message, job_id, updated_at)
			VALUES ($1, $2, $3, $4, $5, $6, false, NULL, 'check', $7, $8, $9, $10)
			ON CONFLICT (device_id, item_key) DO UPDATE SET state = EXCLUDED.state, choice = EXCLUDED.choice,
				last_action = 'check', catalog_tag = EXCLUDED.catalog_tag, message = EXCLUDED.message, job_id = EXCLUDED.job_id, updated_at = EXCLUDED.updated_at`,
			r.Device, it.Key, org, site, it.State, it.Choice, pl.Catalog, msg, r.Job, s.now())
	}
	return err
}
