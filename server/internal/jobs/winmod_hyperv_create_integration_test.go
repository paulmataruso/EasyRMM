//go:build integration

package jobs

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	hvmod "github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv"
)

// vm_create through the real winmod path and the real catalogue (ADR-0099 section 4, WP-C), against a real PostgreSQL: who may run
// it, the audit rows, the record of the operation, one operation per opId, the server-only parameters, the checks before a job
// exists, the space reserved for a fixed disk and what a finished create drops.

type createFixture struct {
	*hvFixture
	siteAdmin access.Caller
}

func createFixtureNew(t *testing.T) *createFixture {
	t.Helper()
	f := newFixture(t)
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	if err != nil {
		t.Fatal(err)
	}
	cat, err := winmod.NewCatalog(hvmod.Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	f.svc.SetWinmod(cat, modules.New(f.db, audit.New(f.db, time.Now), log), sealer)
	f.svc.SetStepUp(stepUpStub{})
	h := &hvFixture{fixture: f}
	h.hv = hyperv.New(f.db, f.svc.audit, cat, func(ctx context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage) error {
		h.starts++
		_, err := f.svc.RunWinmod(ctx, c, WinmodInput{DeviceID: device, Action: action, Params: params, Automatic: true})
		return err
	}, log)
	hyperv.MinAgentVersion = "1.0.0-rc.21"
	f.svc.SetOperationGate(h.hv.Gate())
	f.svc.OnWinmodResult(func(ctx context.Context, tx pgx.Tx, ev WinmodResultEvent) error {
		if ev.Action.Module != modules.HyperV {
			return nil
		}
		return h.hv.OnResult(ctx, tx, hyperv.ResultEvent{Action: ev.Action, RunID: ev.RunID, DeviceID: ev.DeviceID, OrgID: ev.OrgID, SiteID: ev.SiteID,
			Result: ev.Result, Params: ev.Params})
	})
	h.dev = f.winmodDevice("HV-HOST", "windows")
	h.setVersion(h.dev, hvAgent)
	h.tech = f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	c := &createFixture{hvFixture: h}
	c.siteAdmin = f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	return c
}

func (c *createFixture) create(who access.Caller, opID uuid.UUID, extra string) (*WinmodRun, error) {
	p := fmt.Sprintf(`{"opId":%q,"name":"web-01","generation":2,"cpuCount":2,"memoryStartupMB":2048,"diskMode":"none"%s}`, opID, extra)
	return c.svc.RunWinmod(c.ctx, who, WinmodInput{DeviceID: c.dev, Action: "hyperv.vm_create", Params: json.RawMessage(p)})
}

const startedResult = `{"opId":%q,"jobId":null,"state":"running","revision":1,"epoch":1,"alreadyStarted":false}`

func TestWinmodHyperVCreateWhoAndAudit(t *testing.T) {
	c := createFixtureNew(t)
	op := uuid.New()
	// A Technician holds hyperv.operate, not hyperv.manage: nothing is queued.
	jobs := func() int { return c.count(`SELECT count(*) FROM jobs`) }
	before := jobs()
	if _, err := c.create(c.tech, uuid.New(), ""); err == nil {
		t.Fatal("a Technician made a virtual machine")
	}
	if jobs() != before || c.count(`SELECT count(*) FROM hyperv_operations`) != 0 {
		t.Error("a refused request left a job or a record")
	}
	// Tier 1: no typed confirmation, no step-up, even when the step-up would refuse.
	c.svc.SetStepUp(stepUpStub{err: fmt.Errorf("no step-up here")})
	run, err := c.create(c.siteAdmin, op, `,"diskMode":"new","diskType":"dynamic","diskSizeGB":40,"path":"D:\\VMs","switchId":"`+uuid.NewString()+`"`)
	if err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("a Site Administrator: %v %v", err, e)
	}
	c.svc.SetStepUp(stepUpStub{})
	// The request is audited with its parameters when the job is made; the record of the operation is in the job's transaction.
	if got := c.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.vm_create'`); !strings.Contains(got, `"web-01"`) || !strings.Contains(got, `"diskMode"`) {
		t.Errorf("the request row: %s", got)
	}
	if c.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND kind = 'create' AND job_id = $2 AND hold`, op, run.JobID) != 1 {
		t.Error("no record of the operation, or it does not hold restarts")
	}
	// The job's parameters carry what the server adds, inside the signed parameters.
	p := c.jobParams(run.JobID)
	if jsonOf(p["_hold"]) != `{"ceilingSeconds":604800,"stalledLimitSeconds":28800}` || p["opId"] != op.String() {
		t.Errorf("params %v", p)
	}
	// The result row names the operation and its state, and the record follows the host's answer.
	c.complete(c.dev, run.RunID, hvLine(true, fmt.Sprintf(startedResult, op), ""))
	if got := c.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.vm_create.result'`); !strings.Contains(got, op.String()) || !strings.Contains(got, `"state"`) {
		t.Errorf("the result row: %s", got)
	}
	if st := c.state(op); st != "sent" && st != "running" {
		t.Errorf("record state %s", st)
	}
}

func TestWinmodHyperVCreateOneOperationPerOpID(t *testing.T) {
	c := createFixtureNew(t)
	op := uuid.New()
	if _, err := c.create(c.siteAdmin, op, ""); err != nil {
		t.Fatal(err)
	}
	jobsBefore := c.count(`SELECT count(*) FROM jobs`)
	_, err := c.create(c.siteAdmin, op, "")
	if e, _ := apperr.As(err); e == nil || e.Kind != apperr.KindConflict || e.Code != "operation_exists" || e.Fields["opId"] != op.String() {
		t.Errorf("a second request with the same opId: %v", err)
	}
	if c.count(`SELECT count(*) FROM jobs`) != jobsBefore || c.count(`SELECT count(*) FROM hyperv_operations`) != 1 {
		t.Error("the second request left a job or a record")
	}
	// A new operation ID is a new operation: the dialog makes one after each refusal.
	if _, err := c.create(c.siteAdmin, uuid.New(), ""); err != nil {
		t.Errorf("a new opId: %v", err)
	}
	if c.count(`SELECT count(*) FROM hyperv_operations`) != 2 {
		t.Error("two operations expected")
	}
}

func TestWinmodHyperVCreateServerOnlyParameters(t *testing.T) {
	c := createFixtureNew(t)
	for _, k := range []string{"_reserved", "_registeredVmIds", "_hold"} {
		_, err := c.create(c.siteAdmin, uuid.New(), fmt.Sprintf(`,%q:{}`, k))
		if e, _ := apperr.As(err); e == nil || e.Code != winmod.ReservedParameterCode {
			t.Errorf("%s: %v", k, err)
		}
	}
	if c.count(`SELECT count(*) FROM hyperv_operations`) != 0 {
		t.Error("a refused request left a record")
	}
}

// What the server refuses before a job exists: a generation 1 machine with a TPM, memory the wrong size, a disk the mode does not name.
func TestWinmodHyperVCreateChecksBeforeAJob(t *testing.T) {
	c := createFixtureNew(t)
	before := c.count(`SELECT count(*) FROM jobs`)
	bad := map[string]string{
		"generation 1 with a TPM":       `,"generation":1,"tpm":true`,
		"generation 1 with Secure Boot": `,"generation":1,"secureBoot":true`,
		"odd memory":                    `,"memoryStartupMB":2049`,
		"dynamic with no maximum":       `,"memoryDynamic":true,"memoryMinMB":512`,
		"a new disk with no size":       `,"diskMode":"new","diskType":"dynamic"`,
		"an existing disk with no path": `,"diskMode":"existing"`,
		"a path that is a pattern":      `,"path":"D:\\VMs\\*"`,
		"a name that is a path":         `,"name":"a\\b"`,
	}
	for name, extra := range bad {
		if strings.Contains(extra, `"name"`) {
			p := fmt.Sprintf(`{"opId":%q,"generation":2,"cpuCount":2,"memoryStartupMB":2048,"diskMode":"none"%s}`, uuid.New(), extra)
			if _, err := c.svc.RunWinmod(c.ctx, c.siteAdmin, WinmodInput{DeviceID: c.dev, Action: "hyperv.vm_create", Params: json.RawMessage(p)}); err == nil {
				t.Errorf("%s was accepted", name)
			}
			continue
		}
		if _, err := c.create(c.siteAdmin, uuid.New(), extra); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	if c.count(`SELECT count(*) FROM jobs`) != before || c.count(`SELECT count(*) FROM hyperv_operations`) != 0 {
		t.Error("a refused request left a job or a record")
	}
}

// A fixed disk reserves its size on the drive of the disk, keyed by the lower-case letter; the next operation is told, and an ended one
// reserves nothing.
func TestWinmodHyperVCreateReservesSpace(t *testing.T) {
	c := createFixtureNew(t)
	const gb = int64(1) << 30
	first, err := c.create(c.siteAdmin, uuid.New(), `,"diskMode":"new","diskType":"fixed","diskSizeGB":100,"path":"D:\\VMs"`)
	if err != nil {
		t.Fatal(err)
	}
	if got := jsonOf(c.jobParams(first.JobID)["_reserved"]); got != `{}` {
		t.Errorf("the first operation was told %s", got)
	}
	second, err := c.create(c.siteAdmin, uuid.New(), `,"name":"web-02","diskMode":"new","diskType":"fixed","diskSizeGB":20,"diskPath":"E:\\Disks\\web-02.vhdx"`)
	if err != nil {
		t.Fatal(err)
	}
	if got := jsonOf(c.jobParams(second.JobID)["_reserved"]); got != fmt.Sprintf(`{"d":%d}`, 100*gb) {
		t.Errorf("the second operation was not told what the first reserved: %s", got)
	}
	third, err := c.create(c.siteAdmin, uuid.New(), `,"name":"web-03","diskMode":"new","diskType":"dynamic","diskSizeGB":500,"path":"D:\\VMs"`)
	if err != nil {
		t.Fatal(err)
	}
	if got := jsonOf(c.jobParams(third.JobID)["_reserved"]); got != fmt.Sprintf(`{"d":%d,"e":%d}`, 100*gb, 20*gb) {
		t.Errorf("reservations are keyed by drive and a dynamic disk adds none: %s", got)
	}
	c.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now(), hold = false`)
	fourth, err := c.create(c.siteAdmin, uuid.New(), `,"name":"web-04"`)
	if err != nil {
		t.Fatal(err)
	}
	if got := jsonOf(c.jobParams(fourth.JobID)["_reserved"]); got != `{}` {
		t.Errorf("an ended operation still reserves: %s", got)
	}
}

// A create waits 5 minutes for its computer, and a finished one drops the VM list, the VM and the tasks, never the inventory or the status.
func TestWinmodHyperVCreateWaitAndDrops(t *testing.T) {
	c := createFixtureNew(t)
	for _, a := range []string{"hyperv.status", "hyperv.inventory", "hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"} {
		c.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
			VALUES ($1, 'hyperv', $2, '', now(), false, '{}')`, c.dev, a)
	}
	op := uuid.New()
	run, err := c.create(c.siteAdmin, op, "")
	if err != nil {
		t.Fatal(err)
	}
	if d := time.Until(run.ExpiresAt) - 5*time.Minute; d > 10*time.Second || d < -10*time.Second {
		t.Errorf("expires in %v, want about 5 minutes", time.Until(run.ExpiresAt))
	}
	c.complete(c.dev, run.RunID, hvLine(true, fmt.Sprintf(startedResult, op), ""))
	have := func(action string) bool {
		return c.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = $2`, c.dev, action) == 1
	}
	for _, kept := range []string{"hyperv.status", "hyperv.inventory"} {
		if !have(kept) {
			t.Errorf("%s was dropped by a create", kept)
		}
	}
	for _, dropped := range []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"} {
		if have(dropped) {
			t.Errorf("%s was kept after a create", dropped)
		}
	}
}

// A refusal before the journal write (a code of the contract's 7.1 list) settles the record "not started": nothing was begun on the host.
func TestWinmodHyperVCreateRefusalSettlesNotStarted(t *testing.T) {
	c := createFixtureNew(t)
	op := uuid.New()
	run, err := c.create(c.siteAdmin, op, `,"isoPath":"D:\\ISO\\gone.iso"`)
	if err != nil {
		t.Fatal(err)
	}
	c.complete(c.dev, run.RunID, hvLine(false, "", `{"code":"iso_missing","message":"The ISO file is not there."}`))
	if st := c.state(op); st != "not_started" {
		t.Errorf("a refusal before the journal write settled as %s", st)
	}
}
