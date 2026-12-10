package software

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Install on check-in. A software policy (or an Office deployment) with the switch on installs its package on a
// computer of its scope when the computer checks in and lacks it, with no one pressing a button. It is the policy
// engine's own evaluation (Evaluate, EvaluateOffice) run for one computer at the moment its inventory arrives.
//
// Inheritance. A package (or an Office deployment) can be listed at the organization, a site and a device group. For
// one computer the most specific scope that names the package decides: a group's entry overrides its site's, which
// overrides the organization's. So switching a policy off, or off auto-install, at a group is how a group opts out of
// what the organization installs everywhere. For Office, the most specific scope that has any deployment decides, and
// every auto-install deployment of that scope applies.
//
// No loop. An install that fails is not repeated at the next check-in: each computer and policy keeps the number of
// attempts and the time before which no new attempt is made (an hour, then 6, 24, 48 and 72 hours), and after
// AutoMaxAttempts the engine stops until an operator presses Install now or Apply, which clears it. A package whose
// presence the inventory cannot show (winget and Chocolatey names are display names) is installed once: a run that
// succeeded counts as done. At most autoSiteLimit installs of a site run at once; the others wait for a later
// check-in.

// Limits of the engine.
const (
	// AutoMaxAttempts is how many installs the engine tries on one computer for one policy.
	AutoMaxAttempts = 5
	autoSiteLimit   = 5
)

var autoBackoff = []time.Duration{time.Hour, 6 * time.Hour, 24 * time.Hour, 48 * time.Hour, 72 * time.Hour}

// scopeRank orders the scopes by how specific they are.
func scopeRank(scope string) int {
	switch scope {
	case ScopeGroup:
		return 3
	case ScopeSite:
		return 2
	}
	return 1
}

// resolvePolicies keeps, per catalog entry, the policy of the most specific scope; of two at one scope the one that
// does not install on check-in wins, so that a doubt is never an install.
func resolvePolicies(ps []*Policy) []*Policy {
	best := map[uuid.UUID]*Policy{}
	var order []uuid.UUID
	for _, p := range ps {
		cur, ok := best[p.CatalogEntryID]
		switch {
		case !ok:
			order = append(order, p.CatalogEntryID)
			best[p.CatalogEntryID] = p
		case scopeRank(p.Scope) > scopeRank(cur.Scope):
			best[p.CatalogEntryID] = p
		case scopeRank(p.Scope) == scopeRank(cur.Scope) && cur.wantsAuto() && !p.wantsAuto():
			best[p.CatalogEntryID] = p
		}
	}
	out := make([]*Policy, 0, len(order))
	for _, id := range order {
		out = append(out, best[id])
	}
	return out
}

// wantsAuto is whether the policy installs its package on check-in.
func (p *Policy) wantsAuto() bool {
	return p.Enabled && p.EntryEnabled && p.AutoInstall && p.Action == ActionInstall
}

func (d *Deployment) wantsAuto() bool { return d.Enabled && d.AutoInstall }

// resolveDeployments keeps the deployments of the most specific scope that has any.
func resolveDeployments(ds []*Deployment) []*Deployment {
	top := 0
	for _, d := range ds {
		top = max(top, scopeRank(d.Scope))
	}
	var out []*Deployment
	for _, d := range ds {
		if scopeRank(d.Scope) == top {
			out = append(out, d)
		}
	}
	return out
}

// autoMem is what the engine remembers of one computer and one policy or deployment.
type autoMem struct {
	attempts int
	next     *time.Time
	last     *time.Time
	job      *uuid.UUID
	note     string
	// running: the last job has an open run; status: how its latest run ended ("" while none).
	running bool
	status  string
}

func autoMemory(ctx context.Context, tx pgx.Tx, ids []uuid.UUID, kind string, ref uuid.UUID) (map[uuid.UUID]autoMem, error) {
	out := map[uuid.UUID]autoMem{}
	if len(ids) == 0 {
		return out, nil
	}
	rows, err := tx.Query(ctx, `SELECT a.device_id, a.attempts, a.next_attempt_at, a.last_attempt_at, a.job_id, a.note,
			EXISTS (SELECT 1 FROM job_runs r WHERE r.job_id = a.job_id AND r.device_id = a.device_id AND r.status IN ('queued', 'sent', 'running')),
			coalesce((SELECT r.status FROM job_runs r WHERE r.job_id = a.job_id AND r.device_id = a.device_id ORDER BY r.created_at DESC LIMIT 1), '')
		FROM auto_install_state a WHERE a.device_id = ANY ($1) AND a.kind = $2 AND a.ref_id = $3`, ids, kind, ref)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var m autoMem
		if err := rows.Scan(&id, &m.attempts, &m.next, &m.last, &m.job, &m.note, &m.running, &m.status); err != nil {
			return nil, err
		}
		out[id] = m
	}
	return out, rows.Err()
}

// autoDecision is what the engine does for one computer and one item.
type autoDecision struct {
	// Run: create the install job.
	Run bool
	// Clear: forget the computer (it has the package).
	Clear bool
	// Note: why nothing was done, one sentence.
	Note string
}

// decideAuto is the rules of "No loop" above. compliant is whether the computer has the package as far as the
// inventory can tell; verifiable whether the inventory can tell at all.
func decideAuto(now time.Time, compliant, verifiable bool, m *autoMem, blocked string, siteBusy bool) autoDecision {
	if compliant {
		return autoDecision{Clear: true}
	}
	if m != nil {
		switch {
		case m.running:
			return autoDecision{Note: "Installing."}
		case !verifiable && m.status == "succeeded":
			return autoDecision{Note: "Installed by an earlier run; the inventory cannot show this package, so it is not repeated."}
		}
	}
	if blocked != "" {
		return autoDecision{Note: blocked}
	}
	if m != nil {
		switch {
		case m.attempts >= AutoMaxAttempts:
			return autoDecision{Note: fmt.Sprintf("Gave up after %d tries; Install now tries again.", m.attempts)}
		case m.next != nil && now.Before(*m.next):
			return autoDecision{Note: "The last try did not finish the install; the next is after " + m.next.UTC().Format("2006-01-02 15:04") + " UTC."}
		}
	}
	if siteBusy {
		return autoDecision{Note: "Waiting: other installs of the site are running."}
	}
	return autoDecision{Run: true}
}

// nextTry is when a new attempt may follow the n-th.
func nextTry(now time.Time, attempts int) time.Time {
	return now.Add(autoBackoff[min(max(attempts, 1), len(autoBackoff))-1])
}

// autoQueue is the check-ins waiting for the engine.
type autoQueue struct {
	mu      sync.Mutex
	pending map[uuid.UUID]bool
	ch      chan uuid.UUID
}

// StartAutoInstall runs the engine's worker until ctx ends; QueueAutoInstall feeds it.
func (s *Service) StartAutoInstall(ctx context.Context, log *slog.Logger) {
	q := &autoQueue{pending: map[uuid.UUID]bool{}, ch: make(chan uuid.UUID, 512)}
	s.autoQ.Store(q)
	go func() {
		sweep := time.NewTicker(15 * time.Minute)
		defer sweep.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-sweep.C:
				// A computer whose back-off has ended is looked at again though its inventory has not changed.
				ids, err := s.autoDue(ctx)
				if err != nil && log != nil {
					log.Warn("auto-install: looking for due computers failed", "error", err)
				}
				for _, id := range ids {
					s.QueueAutoInstall(id)
				}
			case id := <-q.ch:
				q.mu.Lock()
				delete(q.pending, id)
				q.mu.Unlock()
				cctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
				if err := s.AutoInstall(cctx, id); err != nil && ctx.Err() == nil && log != nil {
					log.Warn("auto-install failed", "device", id, "error", err)
				}
				cancel()
			}
		}
	}()
}

// autoDue lists the computers with an install that may be tried again now.
func (s *Service) autoDue(ctx context.Context) ([]uuid.UUID, error) {
	var out []uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT DISTINCT a.device_id FROM auto_install_state a
			WHERE a.attempts > 0 AND a.attempts < $1 AND a.next_attempt_at <= now() LIMIT 200`, AutoMaxAttempts)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			out = append(out, id)
		}
		return rows.Err()
	})
	return out, err
}

// QueueAutoInstall asks the engine to look at a computer that has just checked in. It never blocks: when the queue is
// full the computer's next check-in is the retry.
func (s *Service) QueueAutoInstall(id uuid.UUID) {
	q := s.autoQ.Load()
	if q == nil {
		return
	}
	q.mu.Lock()
	if q.pending[id] {
		q.mu.Unlock()
		return
	}
	q.pending[id] = true
	q.mu.Unlock()
	select {
	case q.ch <- id:
	default:
		q.mu.Lock()
		delete(q.pending, id)
		q.mu.Unlock()
	}
}

// autoItem is one thing the engine would install on a computer.
type autoItem struct {
	kind       string // "policy" or "office"
	ref        uuid.UUID
	name       string
	scope      string
	policy     *Policy
	deployment *Deployment
	// compliant, verifiable and blocked come from the inventory and the last runs.
	compliant, verifiable bool
	blocked               string
	sw                    jobs.Software
}

// AutoInstall looks at one computer that has checked in and starts the installs its scope asks for.
func (s *Service) AutoInstall(ctx context.Context, deviceID uuid.UUID) error {
	var org, site uuid.UUID
	var items []*autoItem
	mem := map[string]map[uuid.UUID]autoMem{}
	busy := false
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var group *uuid.UUID
		var platform, pm string
		err := tx.QueryRow(ctx, `SELECT d.organization_id, d.site_id, d.device_group_id, d.platform, coalesce(i.package_manager, '')
			FROM devices d LEFT JOIN device_inventory i ON i.device_id = d.id
			WHERE d.id = $1 AND d.agent_public_key IS NOT NULL AND NOT d.quick_assist`, deviceID).Scan(&org, &site, &group, &platform, &pm)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		} else if err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT `+policyColumns+policyFrom+`
			WHERE p.organization_id = $1 AND (p.scope = 'org' OR (p.scope = 'site' AND p.site_id = $2) OR (p.scope = 'group' AND p.group_id = $3))`, org, site, group)
		if err != nil {
			return err
		}
		var ps []*Policy
		for rows.Next() {
			p, err := scanPolicy(rows)
			if err != nil {
				rows.Close()
				return err
			}
			if src := p.source(); src.platform == platform && (src.inventory == "" || src.inventory == pm) {
				ps = append(ps, p)
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, p := range resolvePolicies(ps) {
			if !p.wantsAuto() {
				continue
			}
			if p.Source == SourceOffice {
				// A saved Office choice of the catalog (older than deployments) installs the same way.
				if p.office == nil {
					continue
				}
				present, total, err := officePresent(ctx, tx, []uuid.UUID{deviceID}, *p.office)
				if err != nil {
					return err
				}
				blocked, err := officeBlocked(ctx, tx, []uuid.UUID{deviceID}, p.CatalogEntryID)
				if err != nil {
					return err
				}
				dec := EvaluateOffice(ActionInstall, *p.office, present[deviceID], total)
				it := &autoItem{kind: "policy", ref: p.ID, name: p.EntryName, scope: p.Scope, policy: p, compliant: dec.Action == nil, verifiable: true,
					blocked: blocked[deviceID]}
				if dec.Action != nil {
					it.sw = *dec.Action
					it.sw.Office.Activation.SavedFrom = p.CatalogEntryID.String()
				}
				items = append(items, it)
				continue
			}
			have, err := installedOf(ctx, tx, []uuid.UUID{deviceID}, p.Identifier)
			if err != nil {
				return err
			}
			dec := Evaluate(ActionInstall, p.source().manager, p.Identifier, p.versionConstraint, have[deviceID])
			it := &autoItem{kind: "policy", ref: p.ID, name: p.EntryName, scope: p.Scope, policy: p, compliant: dec.Action == nil,
				verifiable: p.Source == SourceApt || p.Source == SourceDnf}
			if dec.Action != nil {
				it.sw = p.decorate(*dec.Action)
			}
			items = append(items, it)
		}
		if platform != "windows" {
			return nil
		}
		drows, err := tx.Query(ctx, `SELECT `+deploymentColumns+deploymentFrom+`
			WHERE d.organization_id = $1 AND (d.scope = 'org' OR (d.scope = 'site' AND d.site_id = $2) OR (d.scope = 'group' AND d.group_id = $3))`, org, site, group)
		if err != nil {
			return err
		}
		var ds []*Deployment
		for drows.Next() {
			d, err := scanDeployment(drows)
			if err != nil {
				drows.Close()
				return err
			}
			ds = append(ds, d)
		}
		drows.Close()
		if err := drows.Err(); err != nil {
			return err
		}
		for _, d := range resolveDeployments(ds) {
			if !d.wantsAuto() {
				continue
			}
			present, total, err := officePresent(ctx, tx, []uuid.UUID{deviceID}, d.Config)
			if err != nil {
				return err
			}
			blocked, err := officeBlocked(ctx, tx, []uuid.UUID{deviceID}, d.ID)
			if err != nil {
				return err
			}
			dec := EvaluateOffice(ActionInstall, d.Config, present[deviceID], total)
			it := &autoItem{kind: "office", ref: d.ID, name: d.Name, scope: d.Scope, deployment: d, compliant: dec.Action == nil, verifiable: true,
				blocked: blocked[deviceID]}
			if dec.Action != nil {
				it.sw = *dec.Action
				it.sw.Office.Activation.SavedFrom = d.ID.String()
			}
			items = append(items, it)
		}
		for _, kind := range []string{"policy", "office"} {
			for _, it := range items {
				if it.kind != kind {
					continue
				}
				if _, ok := mem[kind]; !ok {
					mem[kind] = map[uuid.UUID]autoMem{}
				}
				m, err := autoMemory(ctx, tx, []uuid.UUID{deviceID}, kind, it.ref)
				if err != nil {
					return err
				}
				if v, ok := m[deviceID]; ok {
					mem[kind][it.ref] = v
				}
			}
		}
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM auto_install_state a JOIN job_runs r ON r.job_id = a.job_id AND r.device_id = a.device_id
			WHERE a.site_id = $1 AND r.status IN ('queued', 'sent', 'running')`, site).Scan(&n); err != nil {
			return err
		}
		busy = n >= autoSiteLimit
		return nil
	})
	if err != nil || len(items) == 0 {
		return err
	}
	sys := access.System("auto-install")
	now := time.Now()
	for _, it := range items {
		var m *autoMem
		if v, ok := mem[it.kind][it.ref]; ok {
			m = &v
		}
		dec := decideAuto(now, it.compliant, it.verifiable, m, it.blocked, busy)
		switch {
		case dec.Clear:
			if m != nil {
				if err := s.autoForget(ctx, deviceID, it); err != nil {
					return err
				}
			}
		case !dec.Run:
			if m == nil || m.note != dec.Note {
				if err := s.autoNote(ctx, deviceID, org, site, it, dec.Note); err != nil {
					return err
				}
			}
		default:
			started, err := s.autoStart(ctx, sys, deviceID, org, site, it, m)
			if err != nil {
				return err
			}
			busy = busy || started
		}
	}
	return nil
}

func (s *Service) autoForget(ctx context.Context, device uuid.UUID, it *autoItem) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM auto_install_state WHERE device_id = $1 AND kind = $2 AND ref_id = $3`, device, it.kind, it.ref)
		return err
	})
}

func (s *Service) autoNote(ctx context.Context, device, org, site uuid.UUID, it *autoItem, note string) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO auto_install_state (device_id, kind, ref_id, organization_id, site_id, note) VALUES ($1, $2, $3, $4, $5, $6)
			ON CONFLICT (device_id, kind, ref_id) DO UPDATE SET note = $6, updated_at = now()`, device, it.kind, it.ref, org, site, note)
		return err
	})
}

// autoStart creates the install job and records the attempt. It reports whether a job was made.
func (s *Service) autoStart(ctx context.Context, sys access.Caller, device, org, site uuid.UUID, it *autoItem, m *autoMem) (bool, error) {
	attempts := 0
	if m != nil {
		attempts = m.attempts
	}
	in := jobs.SoftwareInput{DeviceIDs: []uuid.UUID{device}, Software: it.sw, Unattended: it.sw.Manager == jobs.ManagerOffice}
	job, jerr := s.jobs.CreateSoftwareJob(ctx, sys, in)
	now := time.Now()
	var jobID *uuid.UUID
	note, preparing := "", false
	switch {
	case jerr == nil:
		jobID = &job.ID
		attempts++
	default:
		var ae *apperr.Error
		if errors.As(jerr, &ae) && ae.Code == "office_payload_preparing" {
			note, preparing = ae.Message, true
		} else {
			attempts++
			note = "The install could not be started: " + apperrMessage(jerr)
		}
	}
	counted := jobID != nil || (jerr != nil && note != "" && !preparing)
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if !counted {
			// Not an attempt: the files are still coming to the server.
			_, err := tx.Exec(ctx, `INSERT INTO auto_install_state (device_id, kind, ref_id, organization_id, site_id, note) VALUES ($1, $2, $3, $4, $5, $6)
				ON CONFLICT (device_id, kind, ref_id) DO UPDATE SET note = $6, updated_at = now()`, device, it.kind, it.ref, org, site, note)
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO auto_install_state (device_id, kind, ref_id, organization_id, site_id, job_id, attempts, last_attempt_at, next_attempt_at, note)
			VALUES ($1, $2, $3, $4, $5, $6, $7, now(), $8, $9)
			ON CONFLICT (device_id, kind, ref_id) DO UPDATE SET job_id = coalesce($6, auto_install_state.job_id), attempts = $7,
				last_attempt_at = now(), next_attempt_at = $8, note = $9, updated_at = now()`,
			device, it.kind, it.ref, org, site, jobID, attempts, nextTry(now, attempts), note); err != nil {
			return err
		}
		det := map[string]any{"kind": it.kind, "name": it.name, "scope": it.scope, "attempt": attempts, "started": jobID != nil}
		if jobID != nil {
			det["jobId"] = jobID.String()
		}
		if note != "" {
			det["note"] = note
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: sys.Actor, Action: "software.autoinstall", OrganizationID: org, SiteID: site,
			TargetType: "device", TargetID: device.String(), Outcome: audit.Success, Details: det})
	})
	return jobID != nil, err
}

// AutoInstallItem is one line of a scope's install-on-check-in list.
type AutoInstallItem struct {
	// Kind is "policy" (a package of the catalog) or "office" (an Office deployment).
	Kind   string    `json:"kind"`
	ID     uuid.UUID `json:"id"`
	Name   string    `json:"name"`
	Source string    `json:"source"`
	// Scope, SiteName and GroupName say where it is defined; Inherited is true when that is wider than the scope asked
	// about.
	Scope     string `json:"scope"`
	SiteName  string `json:"siteName"`
	GroupName string `json:"groupName"`
	Inherited bool   `json:"inherited"`
	// Installs: it installs on check-in here. When false the entry is the opt-out that stops a wider scope's install.
	Installs bool `json:"installs"`
	// Overrides names the wider entry this one opts out of or replaces, when there is one.
	Overrides string `json:"overrides,omitempty"`
}

// AutoInstallList is the list of what installs on check-in in a scope, with what the scope inherits: org alone, or a
// site, or a device group of a site.
func (s *Service) AutoInstallList(ctx context.Context, c access.Caller, org uuid.UUID, site, group *uuid.UUID) ([]AutoInstallItem, error) {
	res := rbac.Org(org)
	if site != nil {
		res = rbac.Site(org, *site)
	}
	if !c.Can(rbac.PermSoftwareManage, res) {
		return nil, apperr.NotFound()
	}
	if group != nil && site == nil {
		return nil, apperr.Invalid("siteId", "Choose the group's site.")
	}
	view := ScopeOrg
	switch {
	case group != nil:
		view = ScopeGroup
	case site != nil:
		view = ScopeSite
	}
	covers := func(scope string, sid, gid *uuid.UUID) bool {
		switch scope {
		case ScopeOrg:
			return true
		case ScopeSite:
			return site != nil && sid != nil && *sid == *site
		}
		return group != nil && gid != nil && *gid == *group
	}
	var ps []*Policy
	var ds []*Deployment
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+policyColumns+policyFrom+` WHERE p.organization_id = $1`, org)
		if err != nil {
			return err
		}
		for rows.Next() {
			p, err := scanPolicy(rows)
			if err != nil {
				rows.Close()
				return err
			}
			if covers(p.Scope, p.SiteID, p.GroupID) {
				ps = append(ps, p)
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		drows, err := tx.Query(ctx, `SELECT `+deploymentColumns+deploymentFrom+` WHERE d.organization_id = $1 ORDER BY lower(d.name)`, org)
		if err != nil {
			return err
		}
		defer drows.Close()
		for drows.Next() {
			d, err := scanDeployment(drows)
			if err != nil {
				return err
			}
			if covers(d.Scope, d.SiteID, d.GroupID) {
				ds = append(ds, d)
			}
		}
		return drows.Err()
	})
	if err != nil {
		return nil, err
	}
	out := []AutoInstallItem{}
	for _, p := range resolvePolicies(ps) {
		// A winner that does not install is listed only when it stands in the way of a wider scope's install.
		var over *Policy
		for _, o := range ps {
			if o.CatalogEntryID == p.CatalogEntryID && scopeRank(o.Scope) < scopeRank(p.Scope) && o.wantsAuto() {
				over = o
			}
		}
		if !p.wantsAuto() && over == nil {
			continue
		}
		it := AutoInstallItem{Kind: "policy", ID: p.ID, Name: p.EntryName, Source: p.Source, Scope: p.Scope, SiteName: p.SiteName,
			GroupName: p.GroupName, Inherited: p.Scope != view, Installs: p.wantsAuto()}
		if over != nil {
			it.Overrides = over.Scope
		}
		out = append(out, it)
	}
	top := resolveDeployments(ds)
	for _, d := range top {
		var over *Deployment
		for _, o := range ds {
			if scopeRank(o.Scope) < scopeRank(d.Scope) && o.wantsAuto() {
				over = o
			}
		}
		if !d.wantsAuto() && over == nil {
			continue
		}
		it := AutoInstallItem{Kind: "office", ID: d.ID, Name: d.Name, Source: "office", Scope: d.Scope, SiteName: d.SiteName,
			GroupName: d.GroupName, Inherited: d.Scope != view, Installs: d.wantsAuto()}
		if over != nil {
			it.Overrides = over.Scope
		}
		out = append(out, it)
	}
	slices.SortStableFunc(out, func(a, b AutoInstallItem) int {
		if a.Installs != b.Installs {
			if a.Installs {
				return -1
			}
			return 1
		}
		return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
	})
	return out, nil
}
