package ntpfleet

import (
	"bytes"
	"context"
	_ "embed" // the Linux script
	"encoding/json"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/ntp"
)

//go:embed linuxntp.sh
var linuxScript string

// ResultPrefix starts the last line of a linux_ntp job's output.
const ResultPrefix = "EASYRMM-LINUXNTP-RESULT-V1 "

// Sweep timing and bounds.
const (
	// SweepEvery is how often the server compares its computers with their policies.
	SweepEvery = 10 * time.Minute
	// Backoff is how long after an attempt the sweep leaves a computer alone.
	Backoff = time.Hour
	// LinuxReadAge is how old a covered Linux computer's report may be before the sweep reads it again, and WindowsReadAge a Windows
	// computer's (every Windows computer, covered or not).
	LinuxReadAge   = time.Hour
	WindowsReadAge = time.Hour
	// FreshAge is how recent a report must be for a read to leave the computer alone: the console reads what it shows by itself,
	// and a tab opened twice in a minute asks the computer once.
	FreshAge = 2 * time.Minute
	// maxPerSweep bounds the jobs one sweep starts.
	maxPerSweep = 100
	// maxFleet bounds the computers a fleet lists.
	maxFleet = 500
	// linuxTimeout is the job's time limit in seconds.
	linuxTimeout = 120
)

// Runner starts jobs: *jobs.Service.
type Runner interface {
	RunWinmod(ctx context.Context, c access.Caller, in jobs.WinmodInput) (*jobs.WinmodRun, error)
	CreateNativeJob(ctx context.Context, c access.Caller, device uuid.UUID, in jobs.NativeJob) (*jobs.Job, error)
}

// Service is the module's server side.
type Service struct {
	db    *database.DB
	audit *audit.Logger
	run   Runner
	log   *slog.Logger
	now   func() time.Time
	// later runs a follow-up read off the caller's path (a goroutine; tests collect and run it), and open says whether any of
	// the runs is still unfinished (the job_runs table; tests stand in).
	later func(func())
	open  func(ctx context.Context, runs []uuid.UUID) (bool, error)
	sleep func(time.Duration) <-chan time.Time
}

// Follow-up read timing: how often it looks at the apply runs, and how long it waits for them before leaving the read to the
// sweep (a run on a computer that went offline stays queued until it expires). A sweep that changes many computers starts
// one follow-up each, so the look is kept infrequent.
const (
	followPoll = 5 * time.Second
	followMax  = 3 * time.Minute
)

// New returns a Service. When js is a *jobs.Service it also registers to read the results of linux_ntp jobs.
func New(db *database.DB, auditLog *audit.Logger, run Runner, log *slog.Logger) *Service {
	s := &Service{db: db, audit: auditLog, run: run, log: log, now: time.Now, later: func(fn func()) { go fn() }}
	s.open = s.runsOpen
	s.sleep = time.After
	if js, ok := run.(*jobs.Service); ok {
		js.RegisterNative(jobs.KindLinuxNTP, s.record)
	}
	return s
}

// row is one computer with everything its comparison needs.
type row struct {
	ID             uuid.UUID
	Name           string
	Platform       string
	OrganizationID uuid.UUID
	SiteID         uuid.UUID
	SiteName       string
	GroupName      string
	Online         bool
	// Windows' snapshot of ntp.status, and when it was taken.
	winData  []byte
	winTaken *time.Time
	// Linux's report.
	linData  []byte
	linTaken *time.Time

	Attempts  int
	LastApply *time.Time
	Note      string

	Skew *Skew

	policy *Policy
}

// Skew is what the server recorded of the requests it refused for a wrong clock.
type Skew struct {
	Refusals int64     `json:"refusals"`
	FirstAt  time.Time `json:"firstAt"`
	LastAt   time.Time `json:"lastAt"`
	// Seconds is the computer's clock minus the server's at the last refusal; positive means ahead.
	Seconds int32 `json:"seconds"`
}

// filter selects computers.
type filter struct {
	org, site, group, device uuid.UUID
	// withPolicy keeps only the computers a policy covers.
	withPolicy bool
	limit      int
}

const effectivePolicy = `LEFT JOIN LATERAL (SELECT p.id, p.scope, p.ntp_servers, p.windows_timezone, p.linux_timezone, p.allow_domain, p.updated_at
		FROM ntp_policies p WHERE p.enabled AND p.organization_id = d.organization_id AND (
			(p.scope = 'device' AND p.device_id = d.id) OR (p.scope = 'group' AND p.group_id = d.device_group_id)
			OR (p.scope = 'site' AND p.site_id = d.site_id) OR p.scope = 'organization')
		ORDER BY CASE p.scope WHEN 'device' THEN 4 WHEN 'group' THEN 3 WHEN 'site' THEN 2 ELSE 1 END DESC LIMIT 1) ep ON true`

func (s *Service) load(ctx context.Context, tx pgx.Tx, f filter) ([]row, error) {
	rows, err := tx.Query(ctx, `SELECT d.id, d.name, d.platform, d.organization_id, d.site_id, st.name, coalesce(g.name, ''),
			coalesce(d.agent_online_until > $1::timestamptz, false),
			sn.data, sn.taken_at, ds.linux_data, ds.linux_taken_at, coalesce(ds.apply_attempts, 0), ds.last_apply_at, coalesce(ds.last_apply_note, ''),
			k.refusals, k.first_at, k.last_at, k.last_skew_seconds,
			ep.id, ep.scope, ep.ntp_servers, ep.windows_timezone, ep.linux_timezone, ep.allow_domain, ep.updated_at
		FROM devices d JOIN sites st ON st.id = d.site_id
		LEFT JOIN device_groups g ON g.id = d.device_group_id
		LEFT JOIN windows_module_snapshots sn ON sn.device_id = d.id AND sn.action = 'ntp.status' AND sn.params_hash = ''
		LEFT JOIN ntp_device_state ds ON ds.device_id = d.id
		LEFT JOIN device_clock_skew k ON k.device_id = d.id
		`+effectivePolicy+`
		WHERE d.platform IN ('windows', 'linux') AND d.agent_public_key IS NOT NULL AND d.enrolled_at IS NOT NULL
		  AND ($2::uuid IS NULL OR d.organization_id = $2) AND ($3::uuid IS NULL OR d.site_id = $3)
		  AND ($4::uuid IS NULL OR d.device_group_id = $4) AND ($5::uuid IS NULL OR d.id = $5)
		  AND (NOT $6 OR ep.id IS NOT NULL)
		ORDER BY lower(d.name), d.id LIMIT $7`,
		s.now(), nullID(f.org), nullID(f.site), nullID(f.group), nullID(f.device), f.withPolicy, f.limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []row
	for rows.Next() {
		var r row
		var (
			refusals     *int64
			first, last  *time.Time
			skew         *int32
			pid          *uuid.UUID
			scope        *string
			servers      *string
			wz, lz       *string
			allow        *bool
			policyUpdate *time.Time
		)
		if err := rows.Scan(&r.ID, &r.Name, &r.Platform, &r.OrganizationID, &r.SiteID, &r.SiteName, &r.GroupName, &r.Online,
			&r.winData, &r.winTaken, &r.linData, &r.linTaken, &r.Attempts, &r.LastApply, &r.Note,
			&refusals, &first, &last, &skew, &pid, &scope, &servers, &wz, &lz, &allow, &policyUpdate); err != nil {
			return nil, err
		}
		if refusals != nil {
			r.Skew = &Skew{Refusals: *refusals, FirstAt: *first, LastAt: *last, Seconds: *skew}
		}
		if pid != nil {
			r.policy = &Policy{ID: *pid, Scope: *scope, NTPServers: *servers, WindowsTimezone: *wz, LinuxTimezone: *lz, AllowDomain: *allow, Enabled: true}
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

func nullID(id uuid.UUID) any {
	if id == uuid.Nil {
		return nil
	}
	return id
}

// taken is when the computer's state was read, nil when it never was.
func (r *row) taken() *time.Time {
	if r.Platform == "windows" {
		return r.winTaken
	}
	return r.linTaken
}

// want is what the computer's policy asks of it.
func (r *row) want() *Want {
	if r.policy == nil {
		return nil
	}
	servers, _ := Servers(r.policy.NTPServers)
	zone := r.policy.WindowsTimezone
	if r.Platform == "linux" {
		zone = r.policy.LinuxTimezone
	}
	return &Want{Servers: servers, Timezone: zone, AllowDom: r.policy.AllowDomain}
}

// state is the computer's time as a typed value: what the console shows, and what the comparison reads.
type state struct {
	Platform     string   `json:"platform"`
	Known        bool     `json:"known"`
	TakenAt      *string  `json:"takenAt"`
	Timezone     string   `json:"timezone"`
	Servers      []string `json:"servers"`
	Source       string   `json:"source"`
	OffsetMs     *float64 `json:"offsetMs"`
	Synchronized *bool    `json:"synchronized"`
	Service      string   `json:"service"`
	Guarded      bool     `json:"guarded"`
	Domain       string   `json:"domain"`
	Detail       string   `json:"detail"`
}

func (r *row) state() (state, Have) {
	st := state{Platform: r.Platform}
	var h Have
	switch r.Platform {
	case "windows":
		var w ntp.Status
		if r.winData == nil || json.Unmarshal(r.winData, &w) != nil {
			return st, Have{Platform: "windows"}
		}
		h = WindowsHave(w)
		synced := ntp.NotSynced(w) == ""
		st = state{Platform: "windows", Known: true, TakenAt: stamp(r.winTaken), Timezone: w.Timezone.ID, Servers: windowsServers(w.Config.NTPServer),
			Source: w.Service.Source, OffsetMs: w.Service.OffsetMs, Synchronized: &synced, Service: w.Service.State, Guarded: w.Domain.Guarded(),
			Detail: ntp.NotSynced(w)}
		switch {
		case w.Domain.IsPDC:
			st.Domain = "PDC emulator"
		case w.Domain.Role >= 4:
			st.Domain = "Domain controller"
		case w.Domain.Joined:
			st.Domain = "Domain member"
		}
	case "linux":
		var l LinuxStatus
		if r.linData == nil || json.Unmarshal(r.linData, &l) != nil {
			return st, Have{Platform: "linux"}
		}
		h = LinuxHave(l)
		st = state{Platform: "linux", Known: true, TakenAt: stamp(r.linTaken), Timezone: l.Timezone, Servers: l.Managed, Source: l.Source,
			OffsetMs: l.OffsetMs, Synchronized: l.Synchronized, Service: l.Daemon, Detail: l.Error}
	}
	return st, h
}

func stamp(t *time.Time) *string {
	if t == nil {
		return nil
	}
	v := t.UTC().Format(time.RFC3339)
	return &v
}

// FleetDevice is one computer of the fleet view.
type FleetDevice struct {
	ID        uuid.UUID `json:"id"`
	Name      string    `json:"name"`
	Platform  string    `json:"platform"`
	SiteName  string    `json:"siteName"`
	GroupName string    `json:"groupName"`
	Online    bool      `json:"online"`
	// Policy is the scope of the policy that covers the computer, empty for none.
	Policy    string  `json:"policy"`
	Verdict   Verdict `json:"verdict"`
	State     state   `json:"state"`
	Skew      *Skew   `json:"skew"`
	Attempts  int     `json:"attempts"`
	LastApply *string `json:"lastApplyAt"`
	Note      string  `json:"note"`
}

// Fleet is the time state of the computers in a scope.
type Fleet struct {
	Devices []FleetDevice  `json:"devices"`
	Counts  map[string]int `json:"counts"`
	// Truncated: more computers match than are listed.
	Truncated bool `json:"truncated"`
}

// Scope narrows a fleet to an organization, site, group or one device; the most specific one given counts.
type Scope struct {
	OrganizationID, SiteID, GroupID, DeviceID uuid.UUID
}

func (sc Scope) filter(limit int) filter {
	return filter{org: sc.OrganizationID, site: sc.SiteID, group: sc.GroupID, device: sc.DeviceID, limit: limit}
}

func (r *row) fleetDevice() FleetDevice {
	st, have := r.state()
	d := FleetDevice{ID: r.ID, Name: r.Name, Platform: r.Platform, SiteName: r.SiteName, GroupName: r.GroupName, Online: r.Online,
		Verdict: Compare(r.want(), have, r.Attempts), State: st, Skew: r.Skew, Attempts: r.Attempts, LastApply: stamp(r.LastApply), Note: r.Note}
	if r.policy != nil {
		d.Policy = r.policy.Scope
	}
	return d
}

// Fleet lists the Windows and Linux computers the caller can see in a scope, each with its time state and how it
// stands against its policy. It needs device.view at the scope.
func (s *Service) Fleet(ctx context.Context, c access.Caller, sc Scope) (*Fleet, error) {
	if sc.OrganizationID != uuid.Nil && !c.Can(rbac.PermDeviceView, rbac.Org(sc.OrganizationID)) {
		return nil, apperr.Forbidden()
	}
	out := &Fleet{Devices: []FleetDevice{}, Counts: map[string]int{}}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rs, err := s.load(ctx, tx, sc.filter(maxFleet+1))
		if err != nil {
			return err
		}
		if len(rs) > maxFleet {
			rs, out.Truncated = rs[:maxFleet], true
		}
		for i := range rs {
			d := rs[i].fleetDevice()
			out.Devices = append(out.Devices, d)
			out.Counts[d.Verdict.Status]++
			if d.Skew != nil && s.now().Sub(d.Skew.LastAt) < time.Hour {
				out.Counts["clock_refused"]++
			}
		}
		return nil
	})
	return out, err
}

// DeviceTime is the time page of one computer.
type DeviceTime struct {
	FleetDevice
	// Policy details: what the covering policy asks for.
	PolicyServers  string `json:"policyServers"`
	PolicyTimezone string `json:"policyTimezone"`
	AllowDomain    bool   `json:"allowDomain"`
}

// Device reads one computer's time state. It needs device.view on it.
func (s *Service) Device(ctx context.Context, c access.Caller, id uuid.UUID) (*DeviceTime, error) {
	var out *DeviceTime
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rs, err := s.load(ctx, tx, filter{device: id, limit: 1})
		if err != nil {
			return err
		}
		if len(rs) == 0 || !c.Can(rbac.PermDeviceView, rbac.Site(rs[0].OrganizationID, rs[0].SiteID)) {
			return apperr.NotFound()
		}
		r := rs[0]
		out = &DeviceTime{FleetDevice: r.fleetDevice()}
		if r.policy != nil {
			w := r.want()
			out.PolicyServers = strings.Join(w.Servers, " ")
			out.PolicyTimezone = w.Timezone
			out.AllowDomain = w.AllowDom
		}
		return nil
	})
	return out, err
}

// Result is what a bulk apply or read did.
type Result struct {
	// Started is the number of jobs started; the rest were left alone, with the reason counted.
	Started   int            `json:"started"`
	Skipped   map[string]int `json:"skipped"`
	Computers int            `json:"computers"`
}

func (s *Service) candidates(ctx context.Context, c access.Caller, sc Scope, withPolicy bool) ([]row, error) {
	if sc.OrganizationID == uuid.Nil && sc.SiteID == uuid.Nil && sc.GroupID == uuid.Nil && sc.DeviceID == uuid.Nil {
		return nil, apperr.Invalid("scope", "Name an organization, site, group or computer.")
	}
	var out []row
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		f := sc.filter(maxFleet)
		f.withPolicy = withPolicy
		var err error
		out, err = s.load(ctx, tx, f)
		return err
	})
	return out, err
}

// Apply brings the computers of a scope to their policies now, whatever the sweep's backoff and count. It needs
// device.configure on each computer; a computer the caller may not configure is skipped and counted.
func (s *Service) Apply(ctx context.Context, c access.Caller, sc Scope) (*Result, error) {
	rs, err := s.candidates(ctx, c, sc, true)
	if err != nil {
		return nil, err
	}
	res := &Result{Skipped: map[string]int{}, Computers: len(rs)}
	var org, site uuid.UUID
	for i := range rs {
		r := &rs[i]
		org, site = r.OrganizationID, r.SiteID
		if !c.Can(rbac.PermDeviceConfigure, rbac.Site(r.OrganizationID, r.SiteID)) {
			res.Skipped["not_allowed"]++
			continue
		}
		started, why := s.bring(ctx, c, r, false)
		if started {
			res.Started++
		} else {
			res.Skipped[why]++
		}
	}
	if len(rs) > 0 {
		err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: AuditApply, Outcome: audit.Success, OrganizationID: org, SiteID: site,
				TargetType: "ntp_scope", TargetID: scopeID(sc), Details: map[string]any{"computers": len(rs), "started": res.Started, "skipped": res.Skipped}})
		})
	}
	return res, err
}

// Read asks the computers of a scope for their time state: a read of ntp.status on Windows and a linux_ntp status job on
// Linux. The console calls it by itself when a Time tab opens; a computer read in the last FreshAge is left alone.
func (s *Service) Read(ctx context.Context, c access.Caller, sc Scope) (*Result, error) {
	rs, err := s.candidates(ctx, c, sc, false)
	if err != nil {
		return nil, err
	}
	res := &Result{Skipped: map[string]int{}, Computers: len(rs)}
	for i := range rs {
		r := &rs[i]
		if !c.Can(rbac.PermDeviceView, rbac.Site(r.OrganizationID, r.SiteID)) {
			res.Skipped["not_allowed"]++
			continue
		}
		if !r.Online {
			res.Skipped["offline"]++
			continue
		}
		if t := r.taken(); t != nil && s.now().Sub(*t) < FreshAge {
			res.Skipped["fresh"]++
			continue
		}
		if err := s.readOne(ctx, c, r, false); err != nil {
			res.Skipped["refused"]++
			continue
		}
		res.Started++
	}
	return res, nil
}

func scopeID(sc Scope) string {
	for _, id := range []uuid.UUID{sc.DeviceID, sc.GroupID, sc.SiteID, sc.OrganizationID} {
		if id != uuid.Nil {
			return id.String()
		}
	}
	return uuid.Nil.String()
}

func (s *Service) readOne(ctx context.Context, c access.Caller, r *row, automatic bool) error {
	if r.Platform == "windows" {
		_, err := s.run.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: r.ID, Action: "ntp.status", Params: json.RawMessage(`{}`), Automatic: automatic})
		return err
	}
	_, err := s.linuxJob(ctx, c, r, "status", "", "")
	return err
}

// bring starts what a computer needs to match its policy: the time zone, and the servers unless they are left to a
// person. It returns whether it started anything and, when not, why. sweep says it is the sweep (it counts attempts).
func (s *Service) bring(ctx context.Context, c access.Caller, r *row, sweep bool) (bool, string) {
	w := r.want()
	st, have := r.state()
	v := Compare(w, have, 0)
	switch {
	case w == nil:
		return false, "no_policy"
	case !r.Online:
		return false, "offline"
	case !st.Known:
		if err := s.readOne(ctx, c, r, sweep); err != nil {
			return false, "refused"
		}
		return true, ""
	case v.Status == StatusOK:
		return false, "in_step"
	case !v.NeedZone && !v.NeedServers:
		return false, v.Skip
	}
	started := 0
	var firstErr error
	var runs []uuid.UUID
	count := func(id uuid.UUID, err error) {
		if err == nil {
			started++
			if id != uuid.Nil {
				runs = append(runs, id)
			}
		} else if firstErr == nil {
			firstErr = err
		}
	}
	if r.Platform == "windows" {
		if v.NeedZone {
			count(s.winmodRun(ctx, c, r, "ntp.set_timezone", map[string]any{"timezoneId": w.Timezone}, sweep))
		}
		if v.NeedServers {
			count(s.winmodRun(ctx, c, r, "ntp.set_ntp_server", map[string]any{"server": WindowsSource(w.Servers), "syncType": "NTP", "confirmDomain": w.AllowDom && st.Guarded}, sweep))
		}
	} else {
		// One job sets both, and reads the state back when it is done.
		var servers, zone string
		if v.NeedServers {
			servers = strings.Join(w.Servers, " ")
		}
		if v.NeedZone {
			zone = w.Timezone
		}
		_, err := s.linuxJob(ctx, c, r, "apply", servers, zone)
		count(uuid.Nil, err)
	}
	note := ""
	if firstErr != nil {
		note = firstErr.Error()
	}
	if started > 0 && r.Platform == "windows" {
		// Read the state again once the changes have run, so that the next comparison sees them. A read queued now would run
		// beside them and could report the old state, so it waits for their results.
		s.readAfter(c, r, runs)
	}
	s.noteAttempt(ctx, r.ID, started > 0, note)
	if started == 0 {
		return false, "refused"
	}
	return true, ""
}

func (s *Service) winmodRun(ctx context.Context, c access.Caller, r *row, action string, params map[string]any, automatic bool) (uuid.UUID, error) {
	raw, err := json.Marshal(params)
	if err != nil {
		return uuid.Nil, err
	}
	run, err := s.run.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: r.ID, Action: action, Params: raw, Automatic: automatic})
	if err != nil || run == nil {
		return uuid.Nil, err
	}
	return run.RunID, nil
}

// readAfter reads a Windows computer's time state once the given runs have finished (their results are recorded, and a
// change has dropped the old snapshot), off the caller's path. When they have not finished in followMax, the sweep reads it.
func (s *Service) readAfter(c access.Caller, r *row, runs []uuid.UUID) {
	rc := *r
	s.later(func() {
		ctx, cancel := context.WithTimeout(context.Background(), followMax)
		defer cancel()
		for len(runs) > 0 {
			open, err := s.open(ctx, runs)
			if err != nil || ctx.Err() != nil {
				return
			}
			if !open {
				break
			}
			select {
			case <-ctx.Done():
				return
			case <-s.sleep(followPoll):
			}
		}
		if err := s.readOne(ctx, c, &rc, true); err != nil && s.log != nil {
			s.log.Warn("ntp: reading after an apply", "device_id", rc.ID, "error", err)
		}
	})
}

// runsOpen says whether any of the runs is still queued, sent or running.
func (s *Service) runsOpen(ctx context.Context, runs []uuid.UUID) (bool, error) {
	var open bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM job_runs WHERE id = ANY($1) AND status IN ('queued', 'sent', 'running'))`, runs).Scan(&open)
	})
	return open, err
}

// linuxPayload is what a linux_ntp job keeps for its result's reader.
type linuxPayload struct {
	Action string `json:"action"`
}

func (s *Service) linuxJob(ctx context.Context, c access.Caller, r *row, action, servers, zone string) (*jobs.Job, error) {
	payload, err := json.Marshal(linuxPayload{Action: action})
	if err != nil {
		return nil, err
	}
	perm := rbac.PermDeviceConfigure
	label := "Time: set the time servers and time zone"
	if action == "status" {
		perm, label = rbac.PermDeviceView, "Time: read the clock and time service"
	}
	return s.run.CreateNativeJob(ctx, c, r.ID, jobs.NativeJob{
		Kind: jobs.KindLinuxNTP, Name: label + " on " + r.Name, Shell: agentproto.ShellBash, Body: linuxScript, Args: []string{action, servers, zone},
		Timeout: linuxTimeout, Payload: payload, Perm: perm, Verb: "change the time settings", Platform: "linux",
		AuditAction: "device.linux_ntp", Details: map[string]any{"action": action, "servers": servers, "timezone": zone},
	})
}

func (s *Service) noteAttempt(ctx context.Context, device uuid.UUID, started bool, note string) {
	if len(note) > 500 {
		note = note[:500]
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		n := 0
		if started {
			n = 1
		}
		_, err := tx.Exec(ctx, `INSERT INTO ntp_device_state (device_id, apply_attempts, last_apply_at, last_apply_note) VALUES ($1, $2, $3, $4)
			ON CONFLICT (device_id) DO UPDATE SET apply_attempts = ntp_device_state.apply_attempts + $2, last_apply_at = $3, last_apply_note = $4`,
			device, n, s.now(), note)
		return err
	})
	if err != nil && s.log != nil {
		s.log.Warn("ntp: noting an attempt", "device_id", device, "error", err)
	}
}

// SetLinux sets the time servers and the time zone of one Linux computer directly, as a person's act. It needs
// device.configure on it.
func (s *Service) SetLinux(ctx context.Context, c access.Caller, id uuid.UUID, servers, zone string) (*jobs.Job, error) {
	list, ok := Servers(servers)
	f := apperr.Fields{}
	f.Check(ok, "ntpServers", "Give up to 8 host names or addresses, separated by spaces.")
	f.Check(zone == "" || ValidLinuxZone(zone), "timezone", "That is not a time zone name (such as America/New_York).")
	f.Check(len(list) > 0 || zone != "", "ntpServers", "Set the time servers, a time zone, or both.")
	if err := f.Err(); err != nil {
		return nil, err
	}
	d, err := s.Device(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if d.Platform != "linux" {
		return nil, apperr.Invalid("deviceId", "This is not a Linux computer.")
	}
	var site, org uuid.UUID
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, id).Scan(&org, &site)
	})
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermDeviceConfigure, rbac.Site(org, site)) {
		return nil, apperr.Forbidden()
	}
	return s.linuxJob(ctx, c, &row{ID: id, Name: d.Name, Platform: "linux"}, "apply", strings.Join(list, " "), zone)
}

// ReadLinux starts a read of one Linux computer's time. It needs device.view.
func (s *Service) ReadLinux(ctx context.Context, c access.Caller, id uuid.UUID) (*jobs.Job, error) {
	d, err := s.Device(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if d.Platform != "linux" {
		return nil, apperr.Invalid("deviceId", "This is not a Linux computer.")
	}
	return s.linuxJob(ctx, c, &row{ID: id, Name: d.Name, Platform: "linux"}, "status", "", "")
}

// parseResult reads the last line of a linux_ntp job's output.
func parseResult(stdout string) (*LinuxStatus, error) {
	lines := strings.Split(strings.TrimSpace(stdout), "\n")
	last := strings.TrimSpace(lines[len(lines)-1])
	body, ok := strings.CutPrefix(last, ResultPrefix)
	if !ok {
		return nil, fmt.Errorf("it did not end with a result")
	}
	var st LinuxStatus
	dec := json.NewDecoder(bytes.NewReader([]byte(body)))
	if err := dec.Decode(&st); err != nil {
		return nil, fmt.Errorf("its result is not valid")
	}
	return &st, nil
}

// record keeps what a linux_ntp job reported. A refusal fails the run with the script's reason.
func (s *Service) record(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
	st, err := parseResult(r.Stdout)
	if err != nil {
		return jobs.RefusedResult(err.Error())
	}
	var p linuxPayload
	if err := json.Unmarshal(r.Payload, &p); err != nil || st.Action != p.Action {
		return jobs.RefusedResult("its result is for another action")
	}
	raw, err := json.Marshal(st)
	if err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `INSERT INTO ntp_device_state (device_id, linux_data, linux_taken_at) VALUES ($1, $2, $3)
		ON CONFLICT (device_id) DO UPDATE SET linux_data = EXCLUDED.linux_data, linux_taken_at = EXCLUDED.linux_taken_at
		WHERE ntp_device_state.linux_taken_at IS NULL OR ntp_device_state.linux_taken_at <= EXCLUDED.linux_taken_at`, r.Device, raw, r.StartedAt); err != nil {
		return err
	}
	if !st.OK {
		note := st.Code + ": " + st.Error
		if _, err := tx.Exec(ctx, `UPDATE ntp_device_state SET last_apply_note = left($2, 500) WHERE device_id = $1`, r.Device, note); err != nil {
			return err
		}
		return jobs.RefusedResult("refused (" + st.Code + "): " + st.Error)
	}
	if p.Action == "apply" {
		_, err = tx.Exec(ctx, `UPDATE ntp_device_state SET last_apply_note = '' WHERE device_id = $1`, r.Device)
	}
	return err
}

// Sweep compares the computers a policy covers with it and brings back the ones that differ, at most maxPerSweep jobs
// a pass: online computers, outside Backoff of the last attempt, under MaxAttempts tries. A covered Linux computer's state
// is read again when it is older than LinuxReadAge. A computer that matches its policy starts its count again.
//
// It also reads the state of every online Windows computer once an hour (WindowsReadAge), policy or not: the drift and
// not-synchronized alerts judge that reading, and the module-snapshot sweep, which the ADR meant to do it, runs only for
// modules with a role.
func (s *Service) Sweep(ctx context.Context) (int, error) {
	c := access.System("ntp")
	var rs []row
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		rs, err = s.load(ctx, tx, filter{limit: 5000})
		return err
	})
	if err != nil {
		return 0, err
	}
	now := s.now()
	started := 0
	var inStep []uuid.UUID
	for i := range rs {
		r := &rs[i]
		if started >= maxPerSweep || ctx.Err() != nil {
			break
		}
		if !devscope.Allowed(r.OrganizationID) || !r.Online {
			continue
		}
		if r.policy == nil {
			if r.Platform == "windows" && (r.winTaken == nil || now.Sub(*r.winTaken) >= WindowsReadAge) && s.readOne(ctx, c, r, true) == nil {
				started++
			}
			continue
		}
		_, have := r.state()
		v := Compare(r.want(), have, r.Attempts)
		switch {
		case v.Status == StatusOK:
			if r.Attempts > 0 {
				inStep = append(inStep, r.ID)
			}
			if r.Platform == "linux" && (r.linTaken == nil || now.Sub(*r.linTaken) >= LinuxReadAge) {
				if s.readOne(ctx, c, r, true) == nil {
					started++
				}
			}
			continue
		case r.LastApply != nil && now.Sub(*r.LastApply) < Backoff:
			continue
		case v.Status == StatusFailing || v.Status == StatusBlocked:
			continue
		}
		if ok, _ := s.bring(ctx, c, r, true); ok {
			started++
		}
	}
	if len(inStep) > 0 {
		err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, `UPDATE ntp_device_state SET apply_attempts = 0, last_apply_note = '' WHERE device_id = ANY($1)`, inStep)
			return err
		})
	}
	return started, err
}

// Run sweeps until ctx ends.
func (s *Service) Run(ctx context.Context) {
	t := time.NewTicker(SweepEvery)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if _, err := s.Sweep(ctx); err != nil && ctx.Err() == nil && s.log != nil {
				s.log.Warn("ntp: the sweep", "error", err)
			}
		}
	}
}
