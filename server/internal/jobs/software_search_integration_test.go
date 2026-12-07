//go:build integration

package jobs

import (
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// online marks a device's agent as connected and last seen at the given age.
func (f *fixture) online(dev uuid.UUID, age time.Duration) {
	f.t.Helper()
	f.exec(`UPDATE devices SET agent_online_until = now() + interval '1 hour', agent_last_seen_at = now() - make_interval(secs => $2) WHERE id = $1`, dev, age.Seconds())
}

// answerSearch plays the agent: it takes the one job a device was sent and
// answers it, returning what the agent was sent.
func (f *fixture) answerSearch(dev uuid.UUID, status string, exit int, stdout string) agentproto.JobPayload {
	f.t.Helper()
	var p *agentproto.JobPayload
	for i := 0; i < 100 && p == nil; i++ {
		resp, err := f.svc.Poll(f.ctx, dev, nil)
		if err != nil {
			f.t.Fatal(err)
		}
		if len(resp.Jobs) > 0 {
			pl, err := agentproto.VerifyJob(f.key, resp.Jobs[0], dev.String(), time.Now())
			if err != nil {
				f.t.Fatal(err)
			}
			p = &pl
		}
	}
	if p == nil {
		f.t.Fatal("no search job was sent to the device")
	}
	if err := f.svc.Result(f.ctx, dev, uuid.MustParse(p.RunID), agentproto.ResultRequest{Status: status, ExitCode: &exit, StartedAt: time.Now(), Stdout: stdout}); err != nil {
		f.t.Fatal(err)
	}
	return *p
}

type searchDone struct {
	res *SearchResult
	err error
}

func TestSoftwareSearchOnDevice(t *testing.T) {
	f := newFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	lnxOld := f.device(f.hq, "HQ-LNX-OLD", "linux")
	lnxBranch := f.device(f.branch, "BR-LNX", "linux")
	win := f.device(f.hq, "HQ-WIN", "windows")
	other := f.device(f.plant, "PLANT-LNX", "linux")
	t.Cleanup(func() { searchDelivery = 90 * time.Second })

	// No online computer of the platform: an answer, not an error, and no job.
	f.exec(`UPDATE devices SET agent_online_until = now() - interval '1 minute'`)
	res, err := f.svc.SearchOnDevice(f.ctx, tech, SearchInput{Source: SearchAPT, Q: "jq"})
	if err != nil || len(res.Results) != 0 || !strings.Contains(res.Note, "No online Linux computer") {
		t.Fatalf("%+v %v", res, err)
	}
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE kind = 'software_search'`); n != "0" {
		t.Fatalf("%s jobs", n)
	}

	// The most recently seen online computer of the platform that the caller
	// may manage software on is chosen: not the offline one, not the Windows
	// one, not another organization's, not the one in a site the tech has no
	// part in.
	f.online(lnxOld, time.Hour)
	f.online(lnx, time.Minute)
	f.online(lnxBranch, time.Second)
	f.online(win, 0)
	f.online(other, 0)
	f.exec(`UPDATE devices SET agent_online_until = now() - interval '1 minute' WHERE id = $1`, lnxOld)
	id, name, ok, err := f.svc.ChooseSearchDevice(f.ctx, tech, SearchAPT)
	if err != nil || !ok || id != lnx || name != "HQ-LNX" {
		t.Fatalf("chose %v %q %v, %v", id, name, ok, err)
	}
	if _, _, ok, _ := f.svc.ChooseSearchDevice(f.ctx, viewer, SearchAPT); ok {
		t.Fatal("a viewer without software.manage was offered a computer")
	}
	if id, _, _, _ = f.svc.ChooseSearchDevice(f.ctx, f.user("org@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme}), SearchAPT); id != lnxBranch {
		t.Fatalf("an organization admin was offered %v, want the newest, %v", id, lnxBranch)
	}

	// The whole path: the job is hidden, runs EasyRMM's script with the source and
	// the term as arguments, and the answer comes back with where it came from.
	run := func(dev uuid.UUID, in SearchInput, status string, exit int, stdout string) (*SearchResult, agentproto.JobPayload) {
		t.Helper()
		out := make(chan searchDone, 1)
		go func() {
			r, err := f.svc.SearchOnDevice(f.ctx, tech, in)
			out <- searchDone{r, err}
		}()
		p := f.answerSearch(dev, status, exit, stdout)
		d := <-out
		if d.err != nil {
			t.Fatal(d.err)
		}
		return d.res, p
	}
	good := `[{"id":"jq","name":"jq","version":"1.7.1","publisher":"","summary":"JSON tool","source":"apt"},{"id":"-bad","name":"x"}]`
	res, p := run(lnx, SearchInput{Source: SearchAPT, Q: "jq lib"}, StatusSucceeded, 0, good)
	if p.Shell != agentproto.ShellSh || p.Script != searchLinuxScript || !slices.Equal(p.Args, []string{"apt", "jq lib"}) {
		t.Fatalf("payload %+v", p)
	}
	if res.Via != "device" || res.DeviceID != lnx || res.DeviceName != "HQ-LNX" || len(res.Results) != 1 || res.Results[0].ID != "jq" ||
		res.Results[0].Version != "1.7.1" || res.Truncated || !strings.Contains(res.Note, "HQ-LNX") || !strings.Contains(res.Note, "apt update") {
		t.Fatalf("%+v", res)
	}
	// The job is gone, and with it the term; the audit record names the
	// source and the computer, not the term.
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE kind = 'software_search'`); n != "0" {
		t.Fatalf("%s search jobs are left", n)
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'software.package_search' AND device_id = $1 AND details->>'source' = 'apt'`, lnx); n != "1" {
		t.Fatalf("%s package_search audit rows", n)
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE details::text LIKE '%jq lib%'`); n != "0" {
		t.Fatalf("the term is in %s audit rows", n)
	}
	// Not in the Jobs list while it runs either.
	hold := make(chan searchDone, 1)
	go func() {
		r, err := f.svc.SearchOnDevice(f.ctx, tech, SearchInput{Source: SearchDNF, Q: "vim", DeviceID: lnx})
		hold <- searchDone{r, err}
	}()
	for i := 0; i < 100 && f.str(`SELECT count(*)::text FROM jobs WHERE kind = 'software_search'`) == "0"; i++ {
		time.Sleep(20 * time.Millisecond)
	}
	if jl, err := f.svc.ListJobs(f.ctx, tech, JobQuery{}); err != nil {
		t.Fatal(err)
	} else {
		for _, j := range jl {
			if j.Kind == KindSoftwareSearch {
				t.Fatal("a search is in the Jobs list")
			}
		}
	}
	f.answerSearch(lnx, StatusSucceeded, 0, "[]")
	if d := <-hold; d.err != nil || len(d.res.Results) != 0 {
		t.Fatalf("%+v", d)
	}

	// A failure says what the script said.
	res, _ = run(win, SearchInput{Source: SearchWinget, Q: "7zip", DeviceID: win}, StatusFailed, 2, "winget is not installed on this computer.\nmore")
	if len(res.Results) != 0 || res.Note != "winget is not installed on this computer." || res.DeviceName != "HQ-WIN" {
		t.Fatalf("%+v", res)
	}
	// Windows gets the PowerShell script, with the Chocolatey source name.
	res, p = run(win, SearchInput{Source: SearchChoco, Q: "7zip", Feed: "internal"}, StatusSucceeded, 0, `[{"id":"7zip","name":"7zip","version":"26.6.0"}]`)
	if p.Shell != agentproto.ShellPowerShell || p.Script != adminOnlyScript+searchWindowsScript || !slices.Equal(p.Args, []string{"choco", "7zip", "internal"}) ||
		len(res.Results) != 1 || res.Results[0].Source != SearchChoco {
		t.Fatalf("%+v %+v", p, res)
	}

	// Refusals: hostile input before any job; the wrong platform; a computer
	// the caller cannot see; no software.manage; the other organization's.
	for _, in := range []SearchInput{{Source: SearchAPT, Q: "-x"}, {Source: SearchAPT, Q: "a;b"}, {Source: "zypper", Q: "jq"}} {
		if _, err := f.svc.SearchOnDevice(f.ctx, tech, in); err == nil {
			t.Errorf("%+v ran", in)
		}
	}
	_, err = f.svc.SearchOnDevice(f.ctx, tech, SearchInput{Source: SearchAPT, Q: "jq", DeviceID: win})
	fieldErr(t, err, "deviceIds", "Linux")
	if _, err := f.svc.SearchOnDevice(f.ctx, tech, SearchInput{Source: SearchWinget, Q: "jq", DeviceID: lnx}); err == nil {
		t.Fatal("a winget search ran on Linux")
	}
	if _, err := f.svc.SearchOnDevice(f.ctx, tech, SearchInput{Source: SearchAPT, Q: "jq", DeviceID: other}); err == nil {
		t.Fatal("a search ran on another organization's computer")
	}
	if _, err := f.svc.SearchOnDevice(f.ctx, tech, SearchInput{Source: SearchAPT, Q: "jq", DeviceID: lnxBranch}); err == nil {
		t.Fatal("a search ran on a site the technician has no part in")
	}
	if _, err := f.svc.SearchOnDevice(f.ctx, viewer, SearchInput{Source: SearchAPT, Q: "jq", DeviceID: lnx}); err == nil {
		t.Fatal("a viewer searched")
	}
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE kind = 'software_search'`); n != "0" {
		t.Fatalf("%s jobs from refused searches", n)
	}

	// A computer that never takes the job: the search ends with a note, and
	// the run is withdrawn so that it does not start later.
	searchDelivery = -4 * time.Second // the grace of 5 s is then all that is left
	res, err = f.svc.SearchOnDevice(f.ctx, tech, SearchInput{Source: SearchAPT, Q: "jq", DeviceID: lnx})
	if err != nil || !strings.Contains(res.Note, "did not answer") || len(res.Results) != 0 {
		t.Fatalf("%+v %v", res, err)
	}
	if n := f.str(`SELECT count(*)::text FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE j.kind = 'software_search' AND r.status IN ('queued', 'sent', 'running')`); n != "0" {
		t.Fatalf("%s open runs are left", n)
	}
}

// The safety net: a search job that was not removed at once goes with the
// next retention sweep.
func TestSoftwareSearchPurge(t *testing.T) {
	f := newFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	f.online(lnx, 0)
	searchDelivery = 2 * time.Second
	defer func() { searchDelivery = 90 * time.Second }()
	if _, err := f.svc.SearchOnDevice(f.ctx, tech, SearchInput{Source: SearchAPT, Q: "jq", DeviceID: lnx}); err != nil {
		t.Fatal(err)
	}
	// Put one back as if its removal had failed, then age it.
	f.exec(`INSERT INTO jobs (id, script_name, shell, body, body_sha256, args, timeout_seconds, expires_at, created_at, kind, requires)
		VALUES (gen_random_uuid(), 'Package search (apt)', 'sh', 'x', sha256('x'::bytea), '{}', 60, now(), now() - interval '5 minutes', 'software_search', '{}')`)
	if _, err := f.svc.Purge(f.ctx); err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE kind = 'software_search'`); n != "0" {
		t.Fatalf("%s search jobs after the purge", n)
	}
}
