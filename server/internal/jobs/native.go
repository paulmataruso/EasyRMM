package jobs

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Native jobs are jobs of a kind another package owns (ADR-0090): that
// package supplies the script, the arguments and a JSON payload the job
// keeps, and reads the result of each successful run. The jobs package
// signs, delivers, audits and reports them like any other job.

// KindLinuxFirewall is the kind of a Linux firewall job (ADR-0090).
const KindLinuxFirewall = "linux_firewall"

// KindLinuxNTP is the kind of a job that reads or sets the time of a Linux computer (ADR-0086, amendment 1).
const KindLinuxNTP = "linux_ntp"

// KindDiskSelfTest is the kind of a drive self-test job (ADR-0065, slice 7).
const KindDiskSelfTest = "disk_selftest"

// KindLinuxSSH is the kind of the keep, revert and status jobs of an sshd or host-key change (ADR-0102): the actions
// themselves are winmod jobs.
const KindLinuxSSH = "linux_ssh"

// KindWindowsFirewall is the kind of the Windows firewall policy wizard's jobs (ADR-0101): the preview, apply and undo of a policy.
const KindWindowsFirewall = "windows_firewall"

// KindWindowsChange is the kind of the keep, revert and status jobs of a change to a Windows computer (ADR-0101 section 2.4): the same
// jobs serve the firewall rule changes and the firewall wizard's policy.
const KindWindowsChange = "windows_change"

// KindWinUtil is the kind of a WinUtil job (ADR-0109): the apply, undo or check of items of the pinned upstream catalog.
const KindWinUtil = "winutil"

// KindAgentRestart is the kind of a job that restarts the EasyRMM agent.
const KindAgentRestart = "agent_restart"

// NativeJob is what a native job does, on one device.
type NativeJob struct {
	// Kind is a native kind (KindLinuxFirewall, KindDiskSelfTest).
	Kind string
	// Name labels the job in lists.
	Name string
	// Shell and Body are the interpreter and the script; Args its arguments.
	Shell string
	Body  string
	Args  []string
	// Timeout is the job's time limit, in seconds.
	Timeout int
	// Payload is a JSON object the job keeps for the result's reader.
	Payload json.RawMessage
	// Params is a JSON object the agent's native handler takes (ShellNative
	// jobs, ADR-0073); empty for a script. The job requires an agent that
	// takes parameters.
	Params json.RawMessage
	// Perm is the permission the caller needs on the device; Verb names the
	// action in refusals ("change the firewall").
	Perm rbac.Permission
	Verb string
	// Platform is the device platform the job runs on.
	Platform string
	// AuditAction and Details describe the run in the audit log.
	AuditAction string
	Details     map[string]any
	// Requires lists the capabilities the device's agent must accept besides
	// the native shell's; an agent without them is told to update.
	Requires []string
	// Cannot completes "The agent cannot ..." when it lacks one, and What
	// names the job for an agent that has not yet said ("agent restarts").
	Cannot, What string
	// WaitHours is how long to wait for an offline device; zero is the
	// default.
	WaitHours int
	// Action names what a job of this kind does when it writes, for the
	// device-change gate: a write the gate lists is refused while the
	// computer has an open change (revert_pending). Empty for a read, and
	// for the keep, revert and status jobs of a change.
	Action string
	// ChangeControl marks the keep, revert-now and status jobs of a change: no Hyper-V hold keeps them back, so a
	// change on a host with a hold open can always be kept or put back.
	ChangeControl bool
	// Change opens a revertible change for the job (see ChangeRef); it also
	// runs the gate.
	Change *ChangeRef
}

// ChangeRef is a revertible change a job opens on its computer. The server
// records it in the transaction that creates the job.
type ChangeRef struct {
	// OpID is the change's ID, made by the console when its dialog opened.
	OpID uuid.UUID
	// Module names the change (firewall_policy, linux_ssh, ...).
	Module string
	// RoundTrip changes are kept by the server once the agent has run the
	// keep job; others wait for a person.
	RoundTrip bool
	// WindowSeconds is how long the host waits for the keep.
	WindowSeconds int
	// Spec is what the change does; SpecSha its hash, which a preview of the
	// same specification must carry when NeedPreview is set.
	Spec        json.RawMessage
	SpecSha     string
	NeedPreview bool
}

// ChangeHook is the device-change gate (package changes). It runs in the
// transaction that creates a job.
type ChangeHook interface {
	// Gate refuses (revert_pending) a write the computer's open change
	// forbids. kind is the job's kind, action what it does.
	Gate(ctx context.Context, tx pgx.Tx, device uuid.UUID, kind, action string) error
	// Open records a change as armed, after the gate.
	Open(ctx context.Context, tx pgx.Tx, c access.Caller, device uuid.UUID, ref ChangeRef) error
}

// SetChangeHook sets the device-change gate. Call it while the server starts.
func (s *Service) SetChangeHook(h ChangeHook) { s.changes = h }

// gateChange runs the gate for one device's write, and opens its change.
func (s *Service) gateChange(ctx context.Context, tx pgx.Tx, c access.Caller, device uuid.UUID, kind, action string, ref *ChangeRef) error {
	if s.changes == nil {
		return nil
	}
	if err := s.changes.Gate(ctx, tx, device, kind, action); err != nil {
		return err
	}
	if ref == nil {
		return nil
	}
	return s.changes.Open(ctx, tx, c, device, *ref)
}

// NativeResult is a successful run of a native job.
type NativeResult struct {
	Device, Run, Job uuid.UUID
	StartedAt        time.Time
	// Payload is what the job kept (NativeJob.Payload).
	Payload json.RawMessage
	Stdout  string
}

// NativeRecorder reads a native job's result in the result's transaction
// (with the system scope). A result it cannot use is returned as a
// RefusedResult, which fails the run with the reason; any other error
// aborts the report.
type NativeRecorder func(ctx context.Context, tx pgx.Tx, r NativeResult) error

// RefusedResult is an error for a result that cannot be used. Its text
// completes "The script finished, but ".
type RefusedResult string

func (e RefusedResult) Error() string { return string(e) }

// RegisterNative sets who reads the results of a native kind. It is called
// while the server starts, before jobs are delivered.
func (s *Service) RegisterNative(kind string, rec NativeRecorder) {
	if s.natives == nil {
		s.natives = map[string]NativeRecorder{}
	}
	s.natives[kind] = rec
}

// CreateNativeJob starts a native job on one device the caller may act on.
func (s *Service) CreateNativeJob(ctx context.Context, c access.Caller, device uuid.UUID, in NativeJob) (*Job, error) {
	if _, ok := s.natives[in.Kind]; !ok {
		return nil, fmt.Errorf("jobs: no recorder for the kind %q", in.Kind)
	}
	f := apperr.Fields{}
	wait := checkWait(f, in.WaitHours)
	if err := f.Err(); err != nil {
		return nil, err
	}
	args := in.Args
	if args == nil {
		args = []string{} // a job with no arguments carries an empty list, not NULL (the column is not null)
	}
	sp := &spec{
		kind: in.Kind, native: in.Payload, params: in.Params, name: in.Name, shell: in.Shell, body: in.Body, args: args,
		timeout: in.Timeout, auditAction: in.AuditAction, details: in.Details, alsoRequires: in.Requires,
		changeControl: in.ChangeControl,
	}
	r := rule{perm: in.Perm, verb: in.Verb, platforms: []string{in.Platform}, runsOn: "This runs on", requires: in.Requires, cannot: in.Cannot, what: in.What}
	ids := []uuid.UUID{device}
	return s.create(ctx, c, wait, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		ts, err := s.targets(ctx, tx, c, ids, r)
		if err != nil {
			return nil, err
		}
		if in.Action == "" && in.Change == nil {
			return ts, nil
		}
		for _, t := range ts {
			if err := s.gateChange(ctx, tx, c, t.id, in.Kind, in.Action, in.Change); err != nil {
				return nil, err
			}
		}
		return ts, nil
	})
}

// recordNative hands a successful run of a native kind to its recorder; a
// result the recorder refuses fails the run, with the reason.
func (s *Service) recordNative(ctx context.Context, tx pgx.Tx, device, run, job uuid.UUID, started time.Time, stdout string) error {
	var kind string
	var payload json.RawMessage
	if err := tx.QueryRow(ctx, `SELECT kind, native FROM jobs WHERE id = $1`, job).Scan(&kind, &payload); err != nil {
		return err
	}
	rec, ok := s.natives[kind]
	if !ok {
		return nil
	}
	// A savepoint keeps a refused result's partial writes out.
	sub, err := tx.Begin(ctx)
	if err != nil {
		return err
	}
	err = rec(ctx, sub, NativeResult{Device: device, Run: run, Job: job, StartedAt: started, Payload: payload, Stdout: stdout})
	if err == nil {
		return sub.Commit(ctx)
	}
	if rbErr := sub.Rollback(ctx); rbErr != nil {
		return rbErr
	}
	var refused RefusedResult
	if !errors.As(err, &refused) {
		return err
	}
	s.log.Warn("jobs: a native run's result was refused", "kind", kind, "run", run, "device", device, "error", err)
	_, err = tx.Exec(ctx, `UPDATE job_runs SET status = 'failed', error = $2 WHERE id = $1`,
		run, truncateRunes("The script finished, but "+string(refused)+".", 2000))
	return err
}
