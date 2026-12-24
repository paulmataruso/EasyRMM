package trmmimport

import (
	"context"
	"errors"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
)

// Matching (ADR-0123, section 6): a computer has moved when a device enrolled
// with a run's token in its site has its serial and host name, or when the
// installer's answer named the device (move.go). A device of the site with
// the host name only, or a serial only, or a serial another computer shares,
// is offered for a person to confirm. Nothing is guessed across sites.

// ActionMatch is an automatic match, with the role it set.
const ActionMatch = "trmm.match"

// Candidate reasons.
const (
	CandidateHostname     = "same_hostname"
	CandidateSerial       = "same_serial"
	CandidateSharedSerial = "shared_serial"
	CandidateEnrolledRun  = "enrolled_by_run"
)

type waitingComputer struct {
	id, org, site     uuid.UUID
	host, serial      string
	monType           string
	candidate         *uuid.UUID
	candidateReason   string
	tokens            map[uuid.UUID]bool
	lastMovedByPerson *uuid.UUID
}

// Match links the import's computers that are not moved to the devices they
// became, and offers candidates. It is safe to run any number of times.
func (s *Service) Match(ctx context.Context, c access.Caller, importID uuid.UUID) error {
	imp, err := s.GetImport(ctx, c, importID)
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext('trmm_match:' || $1))`, imp.Address); err != nil {
			return err
		}
		// Serials more than one computer of this TRMM has.
		shared := map[string]bool{}
		rows, err := tx.Query(ctx, `SELECT serial FROM trmm_expected_computers WHERE address = $1 AND gone_at IS NULL`, imp.Address)
		if err != nil {
			return err
		}
		count := map[string]int{}
		for rows.Next() {
			var sn string
			if err := rows.Scan(&sn); err != nil {
				rows.Close()
				return err
			}
			if n := NormalSerial(sn); !JunkSerial(n) {
				count[n]++
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for sn, n := range count {
			if n > 1 {
				shared[sn] = true
			}
		}
		rows, err = tx.Query(ctx, `SELECT e.id, e.organization_id, e.site_id, e.hostname, e.serial, e.monitoring_type, e.candidate_device_id, e.candidate_reason,
				(SELECT m.started_by FROM trmm_moves m WHERE m.expected_computer_id = e.id ORDER BY m.created_at DESC LIMIT 1)
			FROM trmm_expected_computers e
			WHERE e.address = $1 AND e.state <> 'moved' AND e.gone_at IS NULL
			ORDER BY e.site_id, lower(e.hostname), e.id`, imp.Address)
		if err != nil {
			return err
		}
		var all []*waitingComputer
		byID := map[uuid.UUID]*waitingComputer{}
		for rows.Next() {
			w := &waitingComputer{tokens: map[uuid.UUID]bool{}}
			if err := rows.Scan(&w.id, &w.org, &w.site, &w.host, &w.serial, &w.monType, &w.candidate, &w.candidateReason, &w.lastMovedByPerson); err != nil {
				rows.Close()
				return err
			}
			all = append(all, w)
			byID[w.id] = w
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		if len(all) == 0 {
			return nil
		}
		rows, err = tx.Query(ctx, `SELECT m.expected_computer_id, m.token_id FROM trmm_moves m
			JOIN trmm_expected_computers e ON e.id = m.expected_computer_id
			WHERE e.address = $1 AND e.state <> 'moved'`, imp.Address)
		if err != nil {
			return err
		}
		for rows.Next() {
			var ec, tok uuid.UUID
			if err := rows.Scan(&ec, &tok); err != nil {
				rows.Close()
				return err
			}
			if w := byID[ec]; w != nil {
				w.tokens[tok] = true
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		devsBySite := map[uuid.UUID][]siteDevice{}
		for _, w := range all {
			if _, ok := devsBySite[w.site]; ok {
				continue
			}
			devs, err := siteDevices(ctx, tx, w.site)
			if err != nil {
				return err
			}
			devsBySite[w.site] = devs
		}
		for _, w := range all {
			devs := devsBySite[w.site]
			dev, by, cand, reason := decide(w, devs, shared)
			if dev != nil {
				tag, err := tx.Exec(ctx, `UPDATE trmm_expected_computers SET state = 'moved', device_id = $2, matched_by = $3, matched_at = $4,
						candidate_device_id = NULL, candidate_reason = ''
					WHERE id = $1 AND state <> 'moved'`, w.id, dev.id, by, s.now())
				if err != nil {
					return err
				}
				if tag.RowsAffected() == 0 {
					continue
				}
				dev.linked = true
				if err := setRole(ctx, tx, dev.id, w.monType, w.lastMovedByPerson); err != nil {
					return err
				}
				if err := s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionMatch, Outcome: audit.Success,
					OrganizationID: w.org, SiteID: w.site, DeviceID: dev.id, TargetType: "trmm_expected_computer", TargetID: w.id.String(),
					Details: map[string]any{"deviceId": dev.id.String(), "matchedBy": by, "hostname": w.host, "role": roleOf(w.monType)}}); err != nil {
					return err
				}
				continue
			}
			var candID *uuid.UUID
			if cand != nil {
				candID = &cand.id
			}
			if !sameUUID(candID, w.candidate) || reason != w.candidateReason {
				if _, err := tx.Exec(ctx, `UPDATE trmm_expected_computers SET candidate_device_id = $2, candidate_reason = $3 WHERE id = $1`,
					w.id, candID, reason); err != nil {
					return err
				}
			}
		}
		return nil
	})
}

func sameUUID(a, b *uuid.UUID) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return *a == *b
}

// decide picks the device a computer is, or one to offer.
func decide(w *waitingComputer, devs []siteDevice, shared map[string]bool) (*siteDevice, string, *siteDevice, string) {
	host, serial := NormalHost(w.host), NormalSerial(w.serial)
	good := !JunkSerial(serial) && !shared[serial]
	var both []*siteDevice
	var hostOnly, serialOnly, byRun *siteDevice
	for i := range devs {
		d := &devs[i]
		if d.linked {
			continue
		}
		sameHost := host != "" && NormalHost(d.host) == host
		sameSerial := !JunkSerial(serial) && NormalSerial(d.serial) == serial
		fromRun := d.token != nil && w.tokens[*d.token]
		switch {
		case sameHost && sameSerial:
			both = append(both, d)
		case sameHost && hostOnly == nil:
			hostOnly = d
		case sameSerial && serialOnly == nil:
			serialOnly = d
		}
		if fromRun && byRun == nil {
			byRun = d
		}
	}
	if len(both) == 1 && good {
		if d := both[0]; d.token != nil && w.tokens[*d.token] {
			return d, "token", nil, ""
		}
		return both[0], "already", nil, ""
	}
	switch {
	case len(both) > 0:
		return nil, "", both[0], CandidateSharedSerial
	case byRun != nil:
		return nil, "", byRun, CandidateEnrolledRun
	case hostOnly != nil:
		return nil, "", hostOnly, CandidateHostname
	case serialOnly != nil:
		return nil, "", serialOnly, CandidateSerial
	}
	return nil, "", nil, ""
}

// ConfirmLink is a person's confirmation that a device of the computer's site
// is the computer.
func (s *Service) ConfirmLink(ctx context.Context, c access.Caller, importID, computerID, deviceID uuid.UUID) (*ProgressComputer, error) {
	imp, err := s.GetImport(ctx, c, importID)
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext('trmm_match:' || $1))`, imp.Address); err != nil {
			return err
		}
		var org, site uuid.UUID
		var state, host, monType string
		err := tx.QueryRow(ctx, `SELECT organization_id, site_id, state, hostname, monitoring_type FROM trmm_expected_computers
			WHERE id = $1 AND address = $2`, computerID, imp.Address).Scan(&org, &site, &state, &host, &monType)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if state == "moved" {
			return apperr.Conflict("trmm_already_moved", host+" is linked to a device already.")
		}
		var devSite uuid.UUID
		var enrolled bool
		var taken bool
		err = tx.QueryRow(ctx, `SELECT d.site_id, d.enrolled_at IS NOT NULL,
				EXISTS (SELECT 1 FROM trmm_expected_computers e WHERE e.device_id = d.id)
			FROM devices d WHERE d.id = $1`, deviceID).Scan(&devSite, &enrolled, &taken)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.Invalid("deviceId", "That device does not exist.")
		}
		if err != nil {
			return err
		}
		switch {
		case devSite != site:
			return apperr.Invalid("deviceId", "Choose a device of the computer's own site: nothing is linked across sites.")
		case !enrolled:
			return apperr.Invalid("deviceId", "That device has not enrolled.")
		case taken:
			return apperr.Invalid("deviceId", "That device is another imported computer already.")
		}
		if _, err := tx.Exec(ctx, `UPDATE trmm_expected_computers SET state = 'moved', device_id = $2, matched_by = 'person', matched_at = $3,
				candidate_device_id = NULL, candidate_reason = '' WHERE id = $1`, computerID, deviceID, s.now()); err != nil {
			return err
		}
		if err := setRole(ctx, tx, deviceID, monType, userID(c)); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionLink, Outcome: audit.Success,
			OrganizationID: org, SiteID: site, DeviceID: deviceID, TargetType: "trmm_expected_computer", TargetID: computerID.String(),
			Details: map[string]any{"deviceId": deviceID.String(), "hostname": host, "role": roleOf(monType)}})
	})
	if err != nil {
		return nil, err
	}
	p, err := s.progress(ctx, c, imp)
	if err != nil {
		return nil, err
	}
	for _, ps := range p.Sites {
		for i := range ps.Computers {
			if ps.Computers[i].ID == computerID {
				return &ps.Computers[i], nil
			}
		}
	}
	return nil, apperr.NotFound()
}

// RefreshPatchPolicies reads, for the moved computers, TRMM's patch policy in
// force (GET /agents/<agent_id>/), four at once. A computer whose TRMM site is
// no longer one of the import's is skipped.
func (s *Service) RefreshPatchPolicies(ctx context.Context, c access.Caller, importID uuid.UUID, key string) (*Progress, error) {
	imp, err := s.GetImport(ctx, c, importID)
	if err != nil {
		return nil, err
	}
	cl, err := s.client(imp.Address, imp.pin, key)
	if err != nil {
		return nil, err
	}
	type target struct {
		id    uuid.UUID
		agent string
	}
	var targets []target
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, trmm_agent_id FROM trmm_expected_computers
			WHERE address = $1 AND state = 'moved' AND gone_at IS NULL AND (trmm_site_id = ANY ($2) OR trmm_agent_id = ANY ($3))
			ORDER BY patch_policy_read_at NULLS FIRST, id LIMIT $4`, imp.Address, imp.wholeSiteIDs(), imp.pickedAgentIDs(), MaxComputers)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var t target
			if err := rows.Scan(&t.id, &t.agent); err != nil {
				return err
			}
			targets = append(targets, t)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	type read struct {
		id      uuid.UUID
		status  string
		patched *bool
		gone    bool
	}
	results := make([]read, len(targets))
	var mu sync.Mutex
	var first error
	sem := make(chan struct{}, s.parallel)
	var wg sync.WaitGroup
	for i, t := range targets {
		sem <- struct{}{}
		wg.Go(func() {
			defer func() { <-sem }()
			d, err := cl.Agent(ctx, t.agent)
			r := read{id: t.id}
			switch {
			case isCode(err, CodeNotFound):
				r.gone = true
			case err != nil:
				mu.Lock()
				if first == nil {
					first = err
				}
				mu.Unlock()
				return
			case !imp.covers(int64(d.SiteID), t.agent):
				return
			default:
				r.status = cleanText(strings.ToLower(string(d.Status)), 40)
				if d.PatchPolicy != nil {
					p := d.PatchPolicy.Approves()
					r.patched = &p
				}
			}
			results[i] = r
		})
	}
	wg.Wait()
	if first != nil && (isCode(first, CodeKeyRefused) || isCode(first, CodeUnreachable) || isCode(first, CodeCertificate)) {
		return nil, first
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		for _, r := range results {
			if r.id == uuid.Nil {
				continue
			}
			if r.gone {
				if _, err := tx.Exec(ctx, `UPDATE trmm_expected_computers SET patched_by_trmm = NULL, patch_policy_read_at = $2 WHERE id = $1`, r.id, s.now()); err != nil {
					return err
				}
				continue
			}
			if _, err := tx.Exec(ctx, `UPDATE trmm_expected_computers SET trmm_status = CASE WHEN $2 = '' THEN trmm_status ELSE $2 END,
					patched_by_trmm = $3, patch_policy_read_at = $4 WHERE id = $1`, r.id, r.status, r.patched, s.now()); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return s.progress(ctx, c, imp)
}

// ProgressCandidate is a device offered for a person to confirm.
type ProgressCandidate struct {
	DeviceID uuid.UUID `json:"deviceId"`
	Name     string    `json:"name"`
	Reason   string    `json:"reason"`
}

// LastMove is a computer's latest install call.
type LastMove struct {
	RunID   uuid.UUID `json:"runId"`
	Outcome string    `json:"outcome"`
	Reason  string    `json:"reason"`
	At      time.Time `json:"at"`
}

// ProgressComputer is an expected computer as the progress page shows it.
type ProgressComputer struct {
	ID                uuid.UUID          `json:"id"`
	TRMMAgentID       string             `json:"trmmAgentId"`
	Hostname          string             `json:"hostname"`
	Serial            string             `json:"serial"`
	MonitoringType    string             `json:"monitoringType"`
	Platform          string             `json:"platform"`
	Arch              string             `json:"arch"`
	OperatingSystem   string             `json:"operatingSystem"`
	TRMMStatus        string             `json:"trmmStatus"`
	LastSeen          *time.Time         `json:"lastSeen"`
	Sort              string             `json:"sort"`
	Reason            string             `json:"reason"`
	State             string             `json:"state"`
	DeviceID          *uuid.UUID         `json:"deviceId"`
	DeviceName        string             `json:"deviceName"`
	MatchedBy         string             `json:"matchedBy"`
	MatchedAt         *time.Time         `json:"matchedAt"`
	Candidate         *ProgressCandidate `json:"candidate"`
	PatchedByTRMM     *bool              `json:"patchedByTrmm"`
	PatchPolicyReadAt *time.Time         `json:"patchPolicyReadAt"`
	Gone              bool               `json:"gone"`
	LastMove          *LastMove          `json:"lastMove"`
}

// ProgressCounts count a site's computers.
type ProgressCounts struct {
	Moved         int `json:"moved"`
	Waiting       int `json:"waiting"`
	Unreachable   int `json:"unreachable"`
	CannotMove    int `json:"cannotMove"`
	PatchedByTRMM int `json:"patchedByTrmm"`
	ToConfirm     int `json:"toConfirm"`
	Gone          int `json:"gone"`
}

// ProgressSite is one EasyRMM site of the import.
type ProgressSite struct {
	SiteID           uuid.UUID          `json:"siteId"`
	Name             string             `json:"name"`
	OrganizationID   uuid.UUID          `json:"organizationId"`
	OrganizationName string             `json:"organizationName"`
	Counts           ProgressCounts     `json:"counts"`
	Computers        []ProgressComputer `json:"computers"`
	// WaitingHostnames are the waiting computers' host names, one a line, to
	// copy.
	WaitingHostnames string `json:"waitingHostnames"`
}

// RunSummary is one run of the import.
type RunSummary struct {
	ID        uuid.UUID      `json:"id"`
	StartedAt time.Time      `json:"startedAt"`
	State     string         `json:"state"`
	Counts    map[string]int `json:"counts"`
}

// Progress is the progress page.
type Progress struct {
	Import *Import        `json:"import"`
	Sites  []ProgressSite `json:"sites"`
	Runs   []RunSummary   `json:"runs"`
}

// GetProgress matches what it can, then answers the import's progress.
func (s *Service) GetProgress(ctx context.Context, c access.Caller, importID uuid.UUID) (*Progress, error) {
	imp, err := s.GetImport(ctx, c, importID)
	if err != nil {
		return nil, err
	}
	if err := s.Match(ctx, c, importID); err != nil {
		return nil, err
	}
	return s.progress(ctx, c, imp)
}

func (s *Service) progress(ctx context.Context, c access.Caller, imp *Import) (*Progress, error) {
	p := &Progress{Sites: []ProgressSite{}, Runs: []RunSummary{}}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		if p.Import, err = s.loadImport(ctx, tx, imp.ID); err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT e.id, e.trmm_agent_id, e.hostname, e.serial, e.monitoring_type, e.plat, e.goarch, e.operating_system,
				e.trmm_status, e.last_seen, e.sort, e.reason, e.state, e.device_id, coalesce(d.name, ''), e.matched_by, e.matched_at,
				e.candidate_device_id, coalesce(cd.name, ''), e.candidate_reason, e.patched_by_trmm, e.patch_policy_read_at, e.gone_at IS NOT NULL,
				e.site_id, s.name, e.organization_id, o.name,
				lm.run_id, lm.outcome, lm.reason, lm.created_at
			FROM trmm_expected_computers e
			JOIN sites s ON s.id = e.site_id
			JOIN organizations o ON o.id = e.organization_id
			LEFT JOIN devices d ON d.id = e.device_id
			LEFT JOIN devices cd ON cd.id = e.candidate_device_id
			LEFT JOIN LATERAL (SELECT m.run_id, m.outcome, m.reason, m.created_at FROM trmm_moves m
				WHERE m.expected_computer_id = e.id ORDER BY m.created_at DESC LIMIT 1) lm ON true
			WHERE e.address = $1 AND (e.trmm_site_id = ANY ($2) OR e.trmm_agent_id = ANY ($3))
			ORDER BY lower(o.name), lower(s.name), s.id, lower(e.hostname), e.id`, imp.Address, imp.wholeSiteIDs(), imp.pickedAgentIDs())
		if err != nil {
			return err
		}
		defer rows.Close()
		idx := map[uuid.UUID]int{}
		for rows.Next() {
			var pc ProgressComputer
			var candID *uuid.UUID
			var candName, candReason, siteName, orgName string
			var site, org uuid.UUID
			var runID *uuid.UUID
			var outcome, reason *string
			var at *time.Time
			if err := rows.Scan(&pc.ID, &pc.TRMMAgentID, &pc.Hostname, &pc.Serial, &pc.MonitoringType, &pc.Platform, &pc.Arch, &pc.OperatingSystem,
				&pc.TRMMStatus, &pc.LastSeen, &pc.Sort, &pc.Reason, &pc.State, &pc.DeviceID, &pc.DeviceName, &pc.MatchedBy, &pc.MatchedAt,
				&candID, &candName, &candReason, &pc.PatchedByTRMM, &pc.PatchPolicyReadAt, &pc.Gone,
				&site, &siteName, &org, &orgName, &runID, &outcome, &reason, &at); err != nil {
				return err
			}
			if candID != nil {
				pc.Candidate = &ProgressCandidate{DeviceID: *candID, Name: candName, Reason: candReason}
			}
			if runID != nil && outcome != nil && reason != nil && at != nil {
				pc.LastMove = &LastMove{RunID: *runID, Outcome: *outcome, Reason: *reason, At: *at}
			}
			i, ok := idx[site]
			if !ok {
				p.Sites = append(p.Sites, ProgressSite{SiteID: site, Name: siteName, OrganizationID: org, OrganizationName: orgName, Computers: []ProgressComputer{}})
				i = len(p.Sites) - 1
				idx[site] = i
			}
			ps := &p.Sites[i]
			switch {
			case pc.Gone:
				ps.Counts.Gone++
			case pc.State == "moved":
				ps.Counts.Moved++
				if pc.PatchedByTRMM != nil && *pc.PatchedByTRMM {
					ps.Counts.PatchedByTRMM++
				}
			case pc.State == "waiting":
				ps.Counts.Waiting++
			case pc.State == "unreachable":
				ps.Counts.Unreachable++
			case pc.State == "cannot_move":
				ps.Counts.CannotMove++
			}
			if pc.Candidate != nil && pc.State != "moved" {
				ps.Counts.ToConfirm++
			}
			ps.Computers = append(ps.Computers, pc)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		rows.Close()
		for i := range p.Sites {
			var hosts []string
			for _, pc := range p.Sites[i].Computers {
				if pc.State == "waiting" && !pc.Gone {
					hosts = append(hosts, pc.Hostname)
				}
			}
			p.Sites[i].WaitingHostnames = strings.Join(hosts, "\n")
		}
		runs, err := tx.Query(ctx, `SELECT run_id, min(created_at), outcome, count(*) FROM trmm_moves WHERE import_id = $1
			GROUP BY run_id, outcome`, imp.ID)
		if err != nil {
			return err
		}
		defer runs.Close()
		byRun := map[uuid.UUID]*RunSummary{}
		for runs.Next() {
			var id uuid.UUID
			var at time.Time
			var outcome string
			var n int
			if err := runs.Scan(&id, &at, &outcome, &n); err != nil {
				return err
			}
			r := byRun[id]
			if r == nil {
				r = &RunSummary{ID: id, StartedAt: at, State: "ended", Counts: map[string]int{}}
				byRun[id] = r
			}
			if at.Before(r.StartedAt) {
				r.StartedAt = at
			}
			r.Counts[outcome] += n
			if outcome == OutcomeQueued || outcome == OutcomeCalling {
				r.State = "running"
			}
		}
		if err := runs.Err(); err != nil {
			return err
		}
		for _, r := range byRun {
			p.Runs = append(p.Runs, *r)
		}
		sort.Slice(p.Runs, func(i, j int) bool { return p.Runs[i].StartedAt.After(p.Runs[j].StartedAt) })
		return nil
	})
	return p, err
}
