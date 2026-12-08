package app

import (
	"context"
	"encoding/json"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

type fakeRunner struct {
	in     jobs.WinmodInput
	caller access.Caller
	run    *jobs.WinmodRun
	result *jobs.WinmodResult
	err    error
}

func (f *fakeRunner) RunWinmod(_ context.Context, c access.Caller, in jobs.WinmodInput) (*jobs.WinmodRun, error) {
	f.caller, f.in = c, in
	return f.run, f.err
}

func (f *fakeRunner) ReadWinmodResult(context.Context, access.Caller, uuid.UUID) (*jobs.WinmodResult, error) {
	return f.result, f.err
}

// The install starts its actions as the caller, with the typed confirmation, and a read of its own is marked automatic.
func TestHypervInstallJobsRun(t *testing.T) {
	run := uuid.New()
	f := &fakeRunner{run: &jobs.WinmodRun{RunID: run}}
	j := hypervInstallJobs{f}
	device := uuid.New()
	got, err := j.Run(context.Background(), access.System("x"), device, "hyperv.vm_agent_install_status", json.RawMessage(`{}`), "")
	if err != nil || got != run {
		t.Fatalf("%v %v", got, err)
	}
	if f.in.DeviceID != device || f.in.Action != "hyperv.vm_agent_install_status" || !f.in.Automatic {
		t.Errorf("%+v", f.in)
	}
	if _, err := j.Run(context.Background(), access.System("x"), device, "hyperv.vm_agent_install_start", json.RawMessage(`{}`), "hyperv.vm_agent_install_start:web"); err != nil || f.in.Confirm != "hyperv.vm_agent_install_start:web" {
		t.Errorf("%+v %v", f.in, err)
	}
	f.err = errors.New("refused")
	if _, err := j.Run(context.Background(), access.System("x"), device, "a", nil, ""); err == nil {
		t.Error("a refusal was swallowed")
	}
}

func TestHypervInstallJobsResult(t *testing.T) {
	yes, no := true, false
	at := time.Now()
	f := &fakeRunner{}
	j := hypervInstallJobs{f}
	dev := uuid.New()
	f.result = &jobs.WinmodResult{DeviceID: dev, Action: "hyperv.vm_agent_preflight", OK: &yes, Data: json.RawMessage(`{"ok":true}`), FinishedAt: &at}
	r, err := j.Result(context.Background(), access.System("x"), uuid.New())
	if err != nil || !r.Done || !r.OK || r.Device != dev || r.Action != "hyperv.vm_agent_preflight" || r.FinishedAt == nil || string(r.Data) != `{"ok":true}` {
		t.Fatalf("%+v %v", r, err)
	}
	f.result = &jobs.WinmodResult{OK: &no, Failure: json.RawMessage(`{"code":"guest_no_route","message":"x"}`)}
	if r, _ = j.Result(context.Background(), access.System("x"), uuid.New()); !r.Done || r.OK || r.Code != "guest_no_route" {
		t.Fatalf("%+v", r)
	}
	f.result = &jobs.WinmodResult{Failure: json.RawMessage(`not json`)}
	if r, _ = j.Result(context.Background(), access.System("x"), uuid.New()); r.Done || r.Code != "" {
		t.Fatalf("a run with no result is not done: %+v", r)
	}
	f.err = errors.New("not found")
	if _, err := j.Result(context.Background(), access.System("x"), uuid.New()); err == nil {
		t.Error("an unreadable run was reported")
	}
}

func TestHypervInstallEvent(t *testing.T) {
	dev := uuid.New()
	ev := jobs.WinmodResultEvent{Action: winmod.Action{Name: "hyperv.vm_agent_install_start"}, DeviceID: dev, Params: []byte(`{"installId":"x"}`),
		Result: &winmod.Result{OK: false, Error: &winmod.ResultError{Code: "guest_auth_failed"}}}
	got := hypervInstallEvent(ev)
	if got.Action != "hyperv.vm_agent_install_start" || got.Device != dev || got.OK || got.ErrCode != "guest_auth_failed" || string(got.Params) != `{"installId":"x"}` {
		t.Errorf("%+v", got)
	}
	ev.Result = &winmod.Result{OK: true, Data: json.RawMessage(`{"a":1}`)}
	if got := hypervInstallEvent(ev); !got.OK || got.ErrCode != "" || string(got.Data) != `{"a":1}` {
		t.Errorf("%+v", got)
	}
	ev.Result = nil
	if got := hypervInstallEvent(ev); got.OK || got.Data != nil {
		t.Errorf("%+v", got)
	}
}

func TestHypervInstallAddresses(t *testing.T) {
	list := []agentapi.Address{{URL: "https://rmm.example.test", KeyPin: "ab"}, {URL: "https://10.0.0.5"}}
	got := hypervInstallAddresses(list)()
	if len(got) != 2 || got[0].URL != "https://rmm.example.test" || got[0].KeyPin != "ab" || got[1].KeyPin != "" {
		t.Errorf("%+v", got)
	}
	if len(hypervInstallAddresses(nil)()) != 0 {
		t.Error("no address, no offer")
	}
}
