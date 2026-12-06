//go:build integration

package jobs

import (
	"bytes"
	"context"
	"encoding/json"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// WP-M1 for WP-M2: the large inputs are filled in at delivery from what StoreJobInput kept, counted in the signed
// size, and deleted when the run settles.
func TestWinmodInputsDeliveredCountedAndDeletedAtSettle(t *testing.T) {
	f := fwFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	act := winmodTestAction("defender.with_inputs", func(a *winmod.Action) {
		a.Inputs = []string{"ca.zip"}
		a.Files = []winmod.ScriptFile{{Name: "lib.sh", Content: []byte("echo lib\n")}}
		a.Permission, a.Freshness = rbac.PermDefenderView, time.Hour
	})
	f.setCatalog(act)
	dev := f.winmodDevice("HQ-LNX", "linux")
	accepts := []string{agentproto.CapJobPwsh, agentproto.CapJobParams, agentproto.CapJobFilesScript, agentproto.CapJobInputs}
	if _, err := f.svc.Poll(f.ctx, dev, accepts); err != nil {
		t.Fatal(err)
	}
	data := bytes.Repeat([]byte("z"), 3<<20)
	var stored agentproto.JobInput
	// A caller's injected parameter must be server-only.
	if _, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: act.Name, Params: json.RawMessage(`{"name":"x"}`),
		Inject: map[string]any{"plain": 1}}); err == nil {
		t.Error("an injected name without an underscore must be refused")
	}
	// The inputs are stored in the job's own transaction, and the injected parameter is signed with the job.
	run, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: act.Name, Params: json.RawMessage(`{"name":"x"}`),
		Inject: map[string]any{"_known": []string{"a"}},
		Inputs: func(ctx context.Context, tx pgx.Tx, o JobInputOwner) error {
			var err error
			stored, err = f.svc.StoreJobInput(ctx, tx, o, "ca.zip", bytes.NewReader(data))
			return err
		}})
	if err != nil {
		t.Fatal(err)
	}
	if got := f.str(`SELECT params->'_known'->>0 FROM jobs WHERE id = $1`, run.JobID); got != "a" {
		t.Errorf("injected parameter: %q", got)
	}
	// The signed size counts the declared input and the file: a payload without them is smaller.
	var withSlots, without int
	f.mustSize(&withSlots, &spec{shell: act.ShellName(), body: act.Script, files: act.JobFiles(), inputs: inputSlots(act)})
	f.mustSize(&without, &spec{shell: act.ShellName(), body: act.Script})
	if withSlots <= without {
		t.Errorf("signed size with files and inputs %d, without %d", withSlots, without)
	}
	resp, err := f.svc.Poll(f.ctx, dev, accepts)
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("%v %d", err, len(resp.Jobs))
	}
	p, err := agentproto.VerifyJob(f.key, resp.Jobs[0], dev.String(), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Inputs) != 1 || p.Inputs[0] != stored || len(p.Files) != 1 {
		t.Errorf("inputs %+v files %+v", p.Inputs, p.Files)
	}
	// While the run is open the input is there; the result removes it.
	left := func() int {
		return f.count(`SELECT count(*) FROM job_run_files WHERE job_id = $1 AND direction = 'in'`, run.JobID)
	}
	if left() != 1 {
		t.Fatalf("inputs before the result: %d", left())
	}
	if st, err := f.svc.Start(f.ctx, dev, run.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	if err := f.svc.Result(f.ctx, dev, run.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: fwResult}); err != nil {
		t.Fatal(err)
	}
	if left() != 0 {
		t.Errorf("inputs after the result: %d, want 0", left())
	}
}

func (f *fixture) mustSize(into *int, sp *spec) {
	f.t.Helper()
	sp.args = []string{}
	n, err := f.svc.signedSize(sp, nil, time.Now(), time.Now().Add(time.Hour))
	if err != nil {
		f.t.Fatal(err)
	}
	*into = n
}
