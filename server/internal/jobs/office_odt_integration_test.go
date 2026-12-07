//go:build integration

package jobs

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// fakeODT is the uploaded Office Deployment Tool of some organizations.
type fakeODT map[uuid.UUID][]byte

func (o fakeODT) OfficeODT(_ context.Context, org uuid.UUID) (io.ReadCloser, int64, string, bool, error) {
	b, ok := o[org]
	if !ok {
		return nil, 0, "", false, nil
	}
	sum := sha256.Sum256(b)
	return io.NopCloser(bytes.NewReader(b)), int64(len(b)), hex.EncodeToString(sum[:]), true, nil
}

// The uploaded Office Deployment Tool travels to each computer as an input of its own run (WP-O6): only the
// organization's own tool, only to agents that fetch inputs, kept for the job's whole wait, deleted when the run
// ends and never touching another computer's copy.
func TestOfficeODTUpload(t *testing.T) {
	f := newFixture(t)
	tool := append([]byte("MZ"), bytes.Repeat([]byte("odt"), 1<<19)...) // 1.5 MB: two chunks
	sum := sha256.Sum256(tool)
	f.svc.SetOfficeODT(fakeODT{f.acme: tool})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	capable := []string{agentproto.CapJobParams, agentproto.CapJobInputs}
	a := f.device(f.hq, "HQ-WIN-A", "windows")
	b := f.device(f.hq, "HQ-WIN-B", "windows")
	old := f.device(f.hq, "HQ-WIN-OLD", "windows")
	other := f.device(f.plant, "PL-WIN", "windows")
	for _, d := range []uuid.UUID{a, b} {
		f.inventory(d, "Windows 11 Pro 23H2", "22631.4460")
		if _, err := f.svc.Poll(f.ctx, d, capable); err != nil {
			t.Fatal(err)
		}
	}
	f.inventory(old, "Windows 11 Pro 23H2", "22631.4460")
	if _, err := f.svc.Poll(f.ctx, old, []string{agentproto.CapJobParams}); err != nil {
		t.Fatal(err)
	}
	f.inventory(other, "Windows 11 Pro 23H2", "22631.4460")
	if _, err := f.svc.Poll(f.ctx, other, capable); err != nil {
		t.Fatal(err)
	}
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	in := func(source string, devs ...uuid.UUID) SoftwareInput {
		return SoftwareInput{DeviceIDs: devs, Software: Software{Action: ActionInstall, Manager: ManagerOffice,
			Office: ltsc2024(func(r *office.Request) { r.ODTSource = source })}}
	}

	// The default: each capable computer of an organization with a tool is given its own copy; an older agent
	// is left to Microsoft's download and the job does not wait for a capability it does not need.
	job, err := f.svc.CreateSoftwareJob(f.ctx, tech, in("", a, b, old))
	if err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM job_run_files WHERE job_id = $1 AND direction = 'in'`, job.ID); n != "2" {
		t.Errorf("%s inputs stored, want 2 (not the older agent's)", n)
	}
	if req := f.str(`SELECT requires::text FROM jobs WHERE id = $1`, job.ID); strings.Contains(req, agentproto.CapJobInputs) {
		t.Errorf("a job that only offers the tool as a fallback requires %s", req)
	}
	if exp := f.str(`SELECT (min(expires_at) > now() + interval '20 hours')::text FROM job_run_files WHERE job_id = $1`, job.ID); exp != "true" {
		t.Errorf("an input must be kept for the job's whole wait (24 hours), not %s", exp)
	}
	got := map[uuid.UUID]agentproto.JobInput{}
	for _, d := range []uuid.UUID{a, b, old} {
		accepts := capable
		if d == old {
			accepts = []string{agentproto.CapJobParams}
		}
		resp, err := f.svc.Poll(f.ctx, d, accepts)
		if err != nil || len(resp.Jobs) != 1 {
			t.Fatalf("poll %v: %+v, %v", d, resp, err)
		}
		p, err := agentproto.VerifyJob(f.key, resp.Jobs[0], d.String(), time.Now())
		if err != nil {
			t.Fatal(err)
		}
		if d == old {
			if len(p.Inputs) != 0 {
				t.Errorf("an agent that cannot fetch inputs was told of %+v", p.Inputs)
			}
			continue
		}
		if len(p.Inputs) != 1 || !strings.HasPrefix(p.Inputs[0].Name, "odt-") || !strings.HasSuffix(p.Inputs[0].Name, ".exe") ||
			p.Inputs[0].SHA256 != hex.EncodeToString(sum[:]) || p.Inputs[0].Size != int64(len(tool)) {
			t.Fatalf("inputs of %v: %+v", d, p.Inputs)
		}
		got[d] = p.Inputs[0]
		var whole []byte
		for i := 0; i < 2; i++ {
			c, err := f.svc.InputChunk(f.ctx, d, uuid.MustParse(p.RunID), p.Inputs[0].Name, i)
			if err != nil {
				t.Fatal(err)
			}
			whole = append(whole, c...)
		}
		if !bytes.Equal(whole, tool) {
			t.Errorf("the chunks of %v are not the uploaded file", d)
		}
	}
	if got[a].Name == got[b].Name {
		t.Errorf("both computers' inputs are named %s", got[a].Name)
	}
	// A computer cannot fetch another computer's copy.
	if _, err := f.svc.InputChunk(f.ctx, b, f.runOn(job, a), got[a].Name, 0); err == nil {
		t.Error("a computer fetched another's input")
	}
	if got := f.str(`SELECT details::text FROM audit_log WHERE action = 'device.software_action' AND device_id = $1`, a); !strings.Contains(got, `"odtUploaded": 2`) {
		t.Errorf("audit %s", got)
	}

	// A run's end deletes its own copy and leaves the other's.
	if st, err := f.svc.Start(f.ctx, a, f.runOn(job, a)); err != nil || !st.Proceed {
		t.Fatalf("start %+v %v", st, err)
	}
	if err := f.svc.Result(f.ctx, a, f.runOn(job, a), agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Interpreter: &agentproto.Interpreter{Path: "powershell.exe"}}); err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM job_run_files WHERE job_id = $1 AND device_id = $2`, job.ID, a); n != "0" {
		t.Errorf("the finished run's input stayed (%s)", n)
	}
	if n := f.str(`SELECT count(*)::text FROM job_run_files WHERE job_id = $1 AND device_id = $2`, job.ID, b); n != "1" {
		t.Errorf("the other run's input is gone (%s)", n)
	}

	// "Use the uploaded tool": every computer must have one to be given, and an agent able to fetch it.
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(office.ODTUploaded, a, old))
	fieldErr(t, err, "office.odtSource", "HQ-WIN-OLD is too old")
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, in(office.ODTUploaded, a, other))
	fieldErr(t, err, "office.odtSource", "No Office Deployment Tool is uploaded for the organization of PL-WIN")
	up, err := f.svc.CreateSoftwareJob(f.ctx, tech, in(office.ODTUploaded, a, b))
	if err != nil {
		t.Fatal(err)
	}
	if req := f.str(`SELECT requires::text FROM jobs WHERE id = $1`, up.ID); !strings.Contains(req, agentproto.CapJobInputs) {
		t.Errorf("a job that insists on the uploaded tool requires %s", req)
	}
	resp, err := f.svc.Poll(f.ctx, b, capable)
	if err != nil || len(resp.Jobs) == 0 {
		t.Fatalf("poll %+v, %v", resp, err)
	}
	var arg office.ScriptInput
	for _, sj := range resp.Jobs {
		p, err := agentproto.VerifyJob(f.key, sj, b.String(), time.Now())
		if err != nil {
			t.Fatal(err)
		}
		if p.JobID == up.ID.String() {
			if len(p.Args) != 1 {
				t.Fatalf("args %q", p.Args)
			}
			if arg, err = decodeOfficeArg(p.Args[0]); err != nil {
				t.Fatal(err)
			}
			if len(p.Inputs) != 1 {
				t.Errorf("inputs %+v", p.Inputs)
			}
		}
	}
	if arg.OdtSource != "uploaded" {
		t.Errorf("the script's input says %q, want uploaded", arg.OdtSource)
	}

	// The tool is a catalog entry, but never a program a job or policy installs.
	hash := hex.EncodeToString(sum[:])
	pkg := f.id(`INSERT INTO software_catalog (organization_id, name, identifier, source, file_path, file_size, sha256, installer_type, office_odt)
		VALUES ($1, 'ODT', 'Office Deployment Tool', 'private', 'x/y/package.exe', $2, $3, 'exe', true) RETURNING id`, f.acme, len(tool), hash)
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, SoftwareInput{DeviceIDs: []uuid.UUID{a}, Software: Software{Action: ActionInstall, Manager: ManagerPrivate,
		Package: "Office Deployment Tool", PackageID: pkg.String(), SHA256: hash, InstallerType: "exe", Size: int64(len(tool))}})
	fieldErr(t, err, "packageId", "does not exist")

	// An organization without a tool: the default sends nothing, and a bad source is refused.
	none, err := f.svc.CreateSoftwareJob(f.ctx, admin, in("", other))
	if err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM job_run_files WHERE job_id = $1`, none.ID); n != "0" {
		t.Errorf("%s inputs for an organization with no tool", n)
	}
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in("elsewhere", a))
	fieldErr(t, err, "office.odtSource", "")
}
