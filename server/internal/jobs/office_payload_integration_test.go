//go:build integration

package jobs

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/officepayload"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// fakePayloads is the server's copy of the Office files in one of two states.
type fakePayloads struct {
	ready bool
	asked []string
}

func (p *fakePayloads) Ready(_ context.Context, channel, edition, build string, langs []string) (*agentproto.OfficePayload, error) {
	p.asked = append(p.asked, channel+"/"+edition+"/"+build+"/"+strings.Join(langs, ","))
	if !p.ready {
		return nil, apperr.Conflict("office_payload_preparing", "The Office files are being downloaded to the server (12% of 3.3 GB). Try again when they are ready.")
	}
	return &agentproto.OfficePayload{ID: "6f1c7c5e-3c1f-4a52-9b53-0d6a5c0c0d11", Build: build,
		Files: []agentproto.OfficePayloadFile{{Name: "Office/Data/v64.cab", Size: 10, SHA256: strings.Repeat("a", 64)}}}, nil
}

func (p *fakePayloads) Ensure(context.Context, string, string, string, []string, bool) (*officepayload.Payload, error) {
	return &officepayload.Payload{State: officepayload.StateQueued}, nil
}

// A "From EasyRMM" install names the server's copy of the files in the signed argument, waits for an agent that
// stages it, and is refused while the copy is not there; Microsoft stays the default.
func TestOfficeInstallFromEasyRMM(t *testing.T) {
	f := newFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	fp := &fakePayloads{}
	f.svc.SetOfficePayloads(fp)
	f.svc.SetOfficeFeed(feedWith{"PerpetualVL2024": "16.0.17932.20500"})
	capable := []string{agentproto.CapJobParams, agentproto.CapOfficePayload}
	d := f.device(f.hq, "HQ-WIN-A", "windows")
	old := f.device(f.hq, "HQ-WIN-OLD", "windows")
	f.inventory(d, "Windows 11 Pro 23H2", "22631.4460")
	f.inventory(old, "Windows 11 Pro 23H2", "22631.4460")
	if _, err := f.svc.Poll(f.ctx, d, capable); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Poll(f.ctx, old, []string{agentproto.CapJobParams}); err != nil {
		t.Fatal(err)
	}
	in := SoftwareInput{DeviceIDs: []uuid.UUID{d, old}, Software: Software{Action: ActionInstall, Manager: ManagerOffice,
		Office: ltsc2024(func(r *office.Request) { r.Source = office.SourceEasyRMM })}}

	// While the files are being downloaded to the server the install is refused, with the progress.
	_, err := f.svc.CreateSoftwareJob(f.ctx, tech, in)
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Code != "office_payload_preparing" || !strings.Contains(ae.Message, "12%") {
		t.Fatalf("while preparing: %v", err)
	}
	if len(fp.asked) != 1 || fp.asked[0] != "PerpetualVL2024/64/16.0.17932.20500/en-us" {
		t.Fatalf("the newest build of the channel was not asked for: %v", fp.asked)
	}
	if n := f.str(`SELECT count(*)::text FROM jobs`); n != "0" {
		t.Fatalf("a job was made while the files were not ready: %s", n)
	}

	// Ready: the job requires the capability, so an older agent is not sent it, and the argument carries the manifest
	// and the build.
	fp.ready = true
	job, err := f.svc.CreateSoftwareJob(f.ctx, tech, in)
	if err != nil {
		t.Fatal(err)
	}
	if req := f.str(`SELECT requires::text FROM jobs WHERE id = $1`, job.ID); !strings.Contains(req, agentproto.CapOfficePayload) {
		t.Errorf("the job does not require %s: %s", agentproto.CapOfficePayload, req)
	}
	if resp, err := f.svc.Poll(f.ctx, old, []string{agentproto.CapJobParams}); err != nil || len(resp.Jobs) != 0 {
		t.Fatalf("an agent that cannot stage the files was sent the job: %+v %v", resp, err)
	}
	resp, err := f.svc.Poll(f.ctx, d, capable)
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("poll: %+v %v", resp, err)
	}
	p, err := agentproto.VerifyJob(f.key, resp.Jobs[0], d.String(), time.Now())
	if err != nil || len(p.Args) != 1 {
		t.Fatalf("verify: %v %+v", err, p)
	}
	raw, err := base64.StdEncoding.DecodeString(p.Args[0])
	if err != nil {
		t.Fatal(err)
	}
	var arg struct {
		Version string `json:"version"`
		Payload *struct {
			ID    string `json:"id"`
			Build string `json:"build"`
			Files []struct {
				Name string `json:"name"`
			} `json:"files"`
		} `json:"payload"`
		SourcePath string `json:"sourcePath"`
	}
	if err := json.Unmarshal(raw, &arg); err != nil {
		t.Fatal(err)
	}
	if arg.Payload == nil || arg.Payload.Build != "16.0.17932.20500" || arg.Version != "16.0.17932.20500" || len(arg.Payload.Files) != 1 || arg.SourcePath != "" {
		t.Fatalf("argument: %s", raw)
	}
	if got := f.str(`SELECT details::text FROM audit_log WHERE action = 'device.software_action' AND device_id = $1`, d); !strings.Contains(got, `"source": "easyrmm"`) {
		t.Errorf("audit %s", got)
	}

	// Microsoft is the default, and the source matters only to an install.
	fp.asked = nil
	if _, err := f.svc.CreateSoftwareJob(f.ctx, tech, SoftwareInput{DeviceIDs: []uuid.UUID{d}, Software: Software{Action: ActionInstall, Manager: ManagerOffice, Office: ltsc2024(nil)}}); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.CreateSoftwareJob(f.ctx, tech, SoftwareInput{DeviceIDs: []uuid.UUID{d}, Software: Software{Action: "update", Manager: ManagerOffice,
		Office: ltsc2024(func(r *office.Request) { r.Source = office.SourceEasyRMM })}}); err != nil {
		t.Fatal(err)
	}
	if len(fp.asked) != 0 {
		t.Errorf("files were asked for by an install from Microsoft or by an update: %v", fp.asked)
	}
	// Without a feed and without a pinned build the newest build is unknown.
	f.svc.SetOfficeFeed(nil)
	if _, err := f.svc.CreateSoftwareJob(f.ctx, tech, in); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("no feed: %v", err)
	}
	// A source that is not offered.
	bad := in
	bad.Office = ltsc2024(func(r *office.Request) { r.Source = "elsewhere" })
	if _, err := f.svc.CreateSoftwareJob(f.ctx, tech, bad); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("bad source: %v", err)
	}
}

// feedWith answers the release feed's two questions for tests.
type feedWith map[string]string

func (f feedWith) Known(channel, version string) bool { return f[channel] == version }
func (f feedWith) Latest(channel string) string       { return f[channel] }
