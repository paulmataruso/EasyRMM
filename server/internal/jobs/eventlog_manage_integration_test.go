//go:build integration

package jobs

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/eventrules"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

var manageAccepts = append([]string{agentproto.CapBuiltin(agentproto.BuiltinEventlog, eventrules.ManageVersion)}, eventlogAccepts...)

type manageFixture struct {
	*eventlogFixture
	siteAdmin, otherSite access.Caller
}

func newManageFixture(t *testing.T) *manageFixture {
	t.Helper()
	e := newEventlogFixture(t)
	m := &manageFixture{eventlogFixture: e}
	m.siteAdmin = e.user("siteadmin@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: e.acme, SiteID: e.hq})
	m.otherSite = e.user("branchadmin@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: e.acme, SiteID: e.branch})
	e.svc.SetStepUp(stepUpStub{})
	if _, err := e.svc.Poll(e.ctx, e.pc, manageAccepts); err != nil {
		t.Fatal(err)
	}
	return m
}

func (m *manageFixture) ask(c access.Caller, r EventlogManageRequest) (*EventlogRun, error) {
	r.DeviceID = m.pc
	return m.svc.CreateEventlogManage(m.ctx, c, r)
}

func (m *manageFixture) mustAsk(c access.Caller, r EventlogManageRequest) *EventlogRun {
	m.t.Helper()
	run, err := m.ask(c, r)
	if err != nil {
		m.t.Fatal(err)
	}
	return run
}

// deliver gives the device's poll to an agent that has the version for changes.
func (m *manageFixture) deliver() []agentproto.JobPayload {
	m.t.Helper()
	resp, err := m.svc.Poll(m.ctx, m.pc, manageAccepts)
	if err != nil {
		m.t.Fatal(err)
	}
	var out []agentproto.JobPayload
	for _, j := range resp.Jobs {
		p, err := agentproto.VerifyJob(m.key, j, m.pc.String(), time.Now())
		if err != nil {
			m.t.Fatalf("a delivered job does not verify: %v", err)
		}
		out = append(out, p)
	}
	return out
}

func (m *manageFixture) report(run *EventlogRun, ch string, mutate func(*eventrules.Change)) {
	m.t.Helper()
	c := eventrules.Change{T: eventrules.LineChange, Channel: ch, Applied: true,
		Before: eventrules.ChannelState{Enabled: true, MaxSize: 20 << 20, Mode: eventrules.ModeOverwrite, Type: "admin"},
		After:  eventrules.ChannelState{Enabled: true, MaxSize: 64 << 20, Mode: eventrules.ModeArchive, Type: "admin"},
		Crash:  &eventrules.Crash{T: eventrules.LineCrash, Value: 0, Set: true}}
	if mutate != nil {
		mutate(&c)
	}
	ls := []string{line(eventrules.Begin{T: eventrules.LineBegin, V: 1, Op: run.Op, Rules: 1, AgentVersion: "1.5.0", Arch: "x64", Clock: "2026-12-03T10:05:00Z"}), line(c),
		line(eventrules.End{T: eventrules.LineEnd, Complete: true, StoppedBy: eventrules.StopEnd})}
	m.answer(run.RunID, agentproto.RunSucceeded, ls)
}

func TestEventlogManageIsGatedStepUpAndRecorded(t *testing.T) {
	m := newManageFixture(t)
	size := int64(64<<20 + 5)
	req := EventlogManageRequest{Op: "configure", Channel: "Application", Agreed: true,
		Setting: &eventrules.Setting{MaxSize: &size, Mode: eventrules.ModeArchive}}

	// Who may: a Technician and a read-only user may not; a site administrator of another site may not.
	for name, c := range map[string]access.Caller{"technician": m.tech, "reader": m.reader, "another site": m.otherSite} {
		if _, err := m.ask(c, req); err == nil {
			t.Errorf("%s changed a log", name)
		}
	}
	// The warnings are read, the step-up is fresh.
	noWarn := req
	noWarn.Agreed = false
	_, err := m.ask(m.siteAdmin, noWarn)
	fieldErr(t, err, "agreed", "read what this change does")
	m.svc.SetStepUp(stepUpStub{err: errors.New("too old")})
	if _, err := m.ask(m.siteAdmin, req); err == nil || !strings.Contains(err.Error(), "too old") {
		t.Fatalf("without a step-up: %v", err)
	}
	m.svc.SetStepUp(nil)
	if _, err := m.ask(m.siteAdmin, req); err == nil {
		t.Fatal("changed a log with no step-up available")
	}
	m.svc.SetStepUp(stepUpStub{})

	run := m.mustAsk(m.siteAdmin, req)
	if k := m.str(`SELECT kind||' '||executor||' '||builtin||' '||lane||' '||hidden||' '||array_to_string(requires, ',') FROM jobs WHERE id = $1`, run.JobID); k !=
		"eventlog_manage builtin eventlog quick true job.structured,builtin.eventlog.v2" {
		t.Errorf("the job: %s", k)
	}
	p := m.deliver()
	if len(p) != 1 {
		t.Fatalf("%d jobs", len(p))
	}
	in, err := eventrules.DecodeInput(p[0].Input)
	if err != nil || in.V != 2 || in.Op != "configure" || in.Setting == nil || *in.Setting.MaxSize != 64<<20+64<<10 || in.Confirmed {
		t.Fatalf("the size is rounded up to 64 KiB: %+v %v", in, err)
	}
	// One change at a time on a computer.
	_, err = m.ask(m.siteAdmin, req)
	if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindConflict {
		t.Fatalf("a second open change: %v", err)
	}
	m.report(run, "Application", nil)

	// The record names the operation and the values, and holds no event.
	d := m.str(`SELECT details::text FROM audit_log WHERE action = 'eventlog.configure'`)
	if !strings.Contains(d, `"operation": "configure"`) || !strings.Contains(d, `"channel": "Application"`) || !strings.Contains(d, `"steppedUp": true`) {
		t.Errorf("the record: %s", d)
	}
	r := m.str(`SELECT details::text FROM audit_log WHERE action = 'eventlog.configure_result'`)
	if !strings.Contains(r, `"applied": true`) || !strings.Contains(r, `"before"`) || !strings.Contains(r, `"after"`) {
		t.Errorf("the result record: %s", r)
	}

	// The change is read by those who may change, with job.view_sensitive, not by a Technician.
	v, err := m.svc.ReadEventlogResult(m.ctx, m.siteAdmin, run.RunID)
	if err != nil || v.State != "reported" || v.Change == nil || !v.Change.Applied || v.Op != "configure" {
		t.Fatalf("%+v %v", v, err)
	}
	if _, err := m.svc.ReadEventlogResult(m.ctx, m.tech, run.RunID); err == nil {
		t.Error("a Technician read a change's result")
	}

	// Undo puts back the values the change reported.
	undo := m.mustAsk(m.siteAdmin, EventlogManageRequest{Op: "undo", Channel: "Application", Agreed: true, PreviousRunID: &run.RunID})
	p = m.deliver()
	in, err = eventrules.DecodeInput(p[0].Input)
	if err != nil || in.Op != "undo" || *in.Setting.MaxSize != 20<<20 || in.Setting.Mode != eventrules.ModeOverwrite || in.Setting.Enabled == nil || !*in.Setting.Enabled {
		t.Fatalf("undo: %+v %v", in, err)
	}
	m.report(undo, "Application", nil)
	// A change that applied nothing cannot be undone; another log's run cannot either.
	_, err = m.ask(m.siteAdmin, EventlogManageRequest{Op: "undo", Channel: "System", Agreed: true, PreviousRunID: &run.RunID})
	if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindConflict {
		t.Errorf("undoing another log: %v", err)
	}
}

func TestEventlogManageSecurityLogRules(t *testing.T) {
	m := newManageFixture(t)
	big := int64(256 << 20)
	grow := EventlogManageRequest{Op: "configure", Channel: "Security", Agreed: true, Setting: &eventrules.Setting{MaxSize: &big},
		TypedDevice: "PC-12", TypedChannel: "security"}

	// A site administrator never changes the Security log; an organization administrator does.
	if _, err := m.ask(m.siteAdmin, grow); err == nil {
		t.Error("a site administrator changed the Security log")
	}
	// Only ever overwrite as needed.
	for _, mode := range []string{eventrules.ModeKeep, eventrules.ModeArchive} {
		r := grow
		r.Setting = &eventrules.Setting{Mode: mode}
		_, err := m.ask(m.orgAdmin, r)
		fieldErr(t, err, "setting", "overwrite events as needed")
	}
	// A size change is treated as a clear: the names are typed.
	noType := grow
	noType.TypedChannel = ""
	_, err := m.ask(m.orgAdmin, noType)
	fieldErr(t, err, "typedChannel", "Type the log's name")
	run := m.mustAsk(m.orgAdmin, grow)
	in, err := eventrules.DecodeInput(m.deliver()[0].Input)
	if err != nil || !in.Confirmed || in.Channels[0] != "Security" {
		t.Fatalf("%+v %v", in, err)
	}
	m.report(run, "Security", func(c *eventrules.Change) { c.After.Mode = eventrules.ModeOverwrite })
	// A mode change alone needs no typing.
	ow := EventlogManageRequest{Op: "configure", Channel: "Security", Agreed: true, Setting: &eventrules.Setting{Mode: eventrules.ModeOverwrite}}
	if _, err := m.ask(m.orgAdmin, ow); err != nil {
		t.Errorf("overwrite as needed: %v", err)
	}
}

func TestEventlogClearNeedsNamesTypedAndIsRecordedWithItsBackup(t *testing.T) {
	m := newManageFixture(t)
	clr := EventlogManageRequest{Op: "clear", Channel: "Microsoft-Windows-X/Operational", Agreed: true, TypedDevice: "PC-12", TypedChannel: "Microsoft-Windows-X/Operational"}
	for name, mut := range map[string]func(*EventlogManageRequest){
		"no device name":  func(r *EventlogManageRequest) { r.TypedDevice = "" },
		"wrong device":    func(r *EventlogManageRequest) { r.TypedDevice = "PC-13" },
		"no channel name": func(r *EventlogManageRequest) { r.TypedChannel = "" },
	} {
		r := clr
		mut(&r)
		if _, err := m.ask(m.siteAdmin, r); err == nil {
			t.Errorf("%s: a clear without its names", name)
		}
	}
	// The Security log needs its own permission.
	sec := clr
	sec.Channel, sec.TypedChannel = "Security", "Security"
	if _, err := m.ask(m.siteAdmin, sec); err == nil {
		t.Error("a site administrator cleared the Security log")
	}
	run := m.mustAsk(m.siteAdmin, clr)
	if k := m.str(`SELECT coalesce(lane, '') FROM jobs WHERE id = $1`, run.JobID); k != "" {
		t.Errorf("a clear is on the normal lane, not %q", k)
	}
	if k := m.str(`SELECT timeout_seconds::text FROM jobs WHERE id = $1`, run.JobID); k != "600" {
		t.Errorf("timeout %s", k)
	}
	if n := m.str(`SELECT count(*)::text FROM audit_log WHERE action = 'eventlog.clear' AND details::text LIKE '%"typedConfirmationMatched": true%'`); n != "1" {
		t.Errorf("%s eventlog.clear records", n)
	}
	m.deliver()
	cl := eventrules.Cleared{T: eventrules.LineCleared, Channel: clr.Channel, CountBefore: 120, SizeBefore: 1 << 20, Backup: "EasyRMM-cleared-X-20261203T100000Z.evtx",
		BackupSize: 4096, BackupSHA256: strings.Repeat("ab", 32), Cleared: true}
	m.answer(run.RunID, agentproto.RunSucceeded, []string{
		line(eventrules.Begin{T: eventrules.LineBegin, V: 1, Op: "clear", Rules: 1, AgentVersion: "1.5.0", Clock: "2026-12-03T10:05:00Z"}), line(cl),
		line(eventrules.End{T: eventrules.LineEnd, Complete: true, StoppedBy: eventrules.StopEnd})})
	r := m.str(`SELECT details::text FROM audit_log WHERE action = 'eventlog.clear_result'`)
	if !strings.Contains(r, cl.BackupSHA256) || !strings.Contains(r, cl.Backup) || !strings.Contains(r, `"cleared": true`) {
		t.Errorf("the record of the clear: %s", r)
	}
	// A report for another log is not kept.
	run2 := m.mustAsk(m.siteAdmin, clr)
	m.deliver()
	cl.Channel = "System"
	m.answer(run2.RunID, agentproto.RunSucceeded, []string{
		line(eventrules.Begin{T: eventrules.LineBegin, V: 1, Op: "clear", Rules: 1, AgentVersion: "1.5.0", Clock: "2026-12-03T10:05:00Z"}), line(cl),
		line(eventrules.End{T: eventrules.LineEnd, Complete: true, StoppedBy: eventrules.StopEnd})})
	if s := m.str(`SELECT status FROM job_runs WHERE id = $1`, run2.RunID); s != "failed" {
		t.Errorf("a report for another log: %s", s)
	}
}

func TestEventlogManageIsRefusedForAnOldAgentAndLinux(t *testing.T) {
	m := newManageFixture(t)
	old := m.device(m.hq, "PC-OLD", "windows")
	if _, err := m.svc.Poll(m.ctx, old, eventlogAccepts); err != nil { // knows the viewer, not v2
		t.Fatal(err)
	}
	_, err := m.svc.CreateEventlogManage(m.ctx, m.siteAdmin, EventlogManageRequest{DeviceID: old, Op: "clear", Channel: "Application", Agreed: true,
		TypedDevice: "PC-OLD", TypedChannel: "Application"})
	fieldErr(t, err, "deviceIds", "PC-OLD's agent cannot")
	tux := m.device(m.hq, "TUX", "linux")
	_, err = m.svc.CreateEventlogManage(m.ctx, m.siteAdmin, EventlogManageRequest{DeviceID: tux, Op: "clear", Channel: "Application", Agreed: true,
		TypedDevice: "TUX", TypedChannel: "Application"})
	fieldErr(t, err, "deviceIds", "Windows")
}
