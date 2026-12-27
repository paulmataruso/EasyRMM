package jobs

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// KindWinmod is the kind of a Windows management module's job (ADR-0073):
// one kind for every module, with the module and action in the job's winmod
// record. Such jobs are hidden from the Jobs list.
const KindWinmod = "winmod"

// How long a winmod job waits for its computer: a job that carries a secret
// is never held longer than the secret's own life.
const (
	winmodWait       = winmod.MaxWait
	winmodSecretWait = winmod.SecretWait
)

// ModuleGate says whether a module may be used for a site: the toggle and
// the development scope (modules.Service.Allowed).
type ModuleGate interface {
	Allowed(ctx context.Context, org, site uuid.UUID, m modules.Module) bool
}

// EscrowGate says whether a computer's recovery key can be escrowed and
// verified now: the keystore is ready, the organization is in the development
// scope and has its escrow key. It is the server's half of the verified-escrow
// gate; the agent's half is that it starts no encryption before the server says
// the key it sent is verified.
type EscrowGate interface {
	EnableReady(ctx context.Context, org, device uuid.UUID) error
}

// SetEscrowGate gives the service the gate native actions that need escrow ask.
func (s *Service) SetEscrowGate(g EscrowGate) { s.escrow = g }

// SetWinmod gives the service the catalog of actions, the module gate and
// the sealer for secrets. Without them no winmod job is made.
func (s *Service) SetWinmod(c *winmod.Catalog, g ModuleGate, sealer *secrets.Sealer) {
	s.catalog, s.gate, s.sealer = c, g, sealer
}

// WinmodResultEvent is what a finished winmod run reported, for a module that keeps something of its own: Group Policy keeps
// the backup a change took first (ADR-0083). Stdout is the run's whole output, which the hook reads before it is scrubbed.
type WinmodResultEvent struct {
	Action                        winmod.Action
	RunID, JobID, DeviceID, OrgID uuid.UUID
	SiteID                        uuid.UUID
	Stdout                        string
	Result                        *winmod.Result
	Params                        []byte
}

// RefusedError is what a hook returns for a result it can never accept (not valid, not of the kind): the run ends
// failed with Reason and the agent is answered as for any recorded result, so it does not send it again. Any other
// hook error is the server's own failure and fails the recording, to be retried.
type RefusedError struct{ Reason string }

func (e *RefusedError) Error() string { return "jobs: result refused: " + e.Reason }

// WinmodResultHook runs in the transaction that records a successful result. A *RefusedError fails the run; any other
// error fails the whole recording.
type WinmodResultHook func(ctx context.Context, tx pgx.Tx, ev WinmodResultEvent) error

// OnWinmodResult registers a hook. Call it while wiring, before the server serves.
func (s *Service) OnWinmodResult(h WinmodResultHook) { s.winmodHooks = append(s.winmodHooks, h) }

// ApprovalGate decides, in the transaction that creates a winmod job, whether the request may run: it refuses one that needs
// two people and has not been approved, and uses up the approval one that has (ADR-0083 section 7).
type ApprovalGate interface {
	CheckWinmod(ctx context.Context, tx pgx.Tx, c access.Caller, org, device uuid.UUID, a winmod.Action, params json.RawMessage) error
}

// PlacementGate decides, while it creates a winmod job, whether the computer is the right one for the change:
// Active Directory refuses a change sent to a controller that is not the one chosen for its domain (ADR-0075 section 3).
type PlacementGate interface {
	CheckPlacement(ctx context.Context, org, device uuid.UUID, a winmod.Action) error
}

// VMGuard decides, in the transaction that creates a winmod job of an action that ends a virtual machine's run (winmod.Action.EndsVM),
// whether the VM may be stopped, reset or deleted now: the agent install refuses it while an install is open in the VM (ADR-0104).
// vmID is the VM's ID, lower case. It returns an *apperr.Error that refuses the request before a job exists.
type VMGuard func(ctx context.Context, tx pgx.Tx, host uuid.UUID, vmID, action string) error

// SetVMGuard gives the service the guard of the virtual machines that are being worked in.
func (s *Service) SetVMGuard(g VMGuard) { s.vmGuard = g }

// SetPlacement gives the service the placement gate.
func (s *Service) SetPlacement(g PlacementGate) { s.placement = g }

// SetApprovals gives the service the approval gate.
func (s *Service) SetApprovals(g ApprovalGate) { s.approvals = g }

// winmodFileRef pins one support file.
type winmodFileRef struct {
	Name   string `json:"name"`
	SHA256 string `json:"sha256"`
}

// winmodRecord is a winmod job's record (jobs.winmod): what ran, without
// any secret value.
type winmodRecord struct {
	Module       string `json:"module"`
	Action       string `json:"action"`
	Version      int    `json:"version"`
	ScriptSHA256 string `json:"scriptSha256"`
	// Files are the hashes of the action's support files, pinned like the script: delivery refuses a catalog that
	// changed since the job was made.
	Files []winmodFileRef `json:"files,omitempty"`
	// Secrets names the parameters sealed apart and placed at delivery.
	Secrets []string `json:"secrets,omitempty"`
	// Subject is the confirmed subject, for destructive actions.
	Subject     string `json:"subject,omitempty"`
	KeepSeconds int    `json:"keepSeconds"`
	// Automatic is set for a read started on its own.
	Automatic bool `json:"automatic,omitempty"`
	// Operation is the kind of the Hyper-V operation the job starts, so that claim never sends it with a held kind.
	Operation string `json:"operation,omitempty"`
}

// WinmodInput asks for one action of a module on one device.
type WinmodInput struct {
	DeviceID uuid.UUID `json:"-"`
	// Action is "<module>.<action>".
	Action string          `json:"-"`
	Params json.RawMessage `json:"params"`
	// Confirm is "<action>:<subject>", for a destructive action.
	Confirm string `json:"confirm"`
	// Automatic marks a read the console or the server started on its own
	// (a tab that opened, the scheduled sweep), not one a person asked for.
	// The job's audit rows say so.
	Automatic bool `json:"-"`
	// Acks are the extra confirmations the person gave beyond the typed one (Hyper-V: "easypatch_no_wait").
	Acks []string `json:"acks"`
	// Inject holds server-only parameters (the "_" rule) that the server's own code adds to the signed parameters after
	// validation, besides what the action's gate, Prepare and CredentialKeys add. Every name starts with an underscore.
	// A request body cannot set it (json:"-"); only the server's own code builds it.
	Inject map[string]any `json:"-"`
	// Inputs, when set, stores the job's large inputs in the transaction that makes the job (StoreJobInput), so that no
	// run is delivered without them; the action must declare them (Action.Inputs). Like Inject, it cannot come from a
	// request body.
	Inputs func(ctx context.Context, tx pgx.Tx, owner JobInputOwner) error `json:"-"`
}

// WinmodRun is what a new action answers: the run to follow.
type WinmodRun struct {
	JobID     uuid.UUID `json:"jobId"`
	RunID     uuid.UUID `json:"runId"`
	Action    string    `json:"action"`
	Status    string    `json:"status"`
	ExpiresAt time.Time `json:"expiresAt"`
	// Generated holds the secrets the server made for the request (a new
	// password), by parameter name. It is in this answer only: the server
	// keeps no copy and nothing shows it again (ADR-0075).
	Generated map[string]string `json:"generated,omitempty"`
}

// errWinmodPin is a script that does not match the hash its job pinned.
var errWinmodPin = errors.New("jobs: a winmod script does not match its pinned hash")

// errSecretGone is a secret already delivered, or expired.
var errSecretGone = errors.New("jobs: a winmod secret is not there to deliver")

// RunWinmod starts one action of a Windows management module on one device
// (ADR-0073). It checks, in this order: the action is in the catalog; its
// parameters match its schema; the caller holds the action's permission on
// the device; the module is on for the device's site and its organization is
// in the development scope; a destructive action's confirmation; and, for a
// destructive or credential action, a step-up. Then it writes the job and
// its audit row, and seals any secret for delivery.
func (s *Service) RunWinmod(ctx context.Context, c access.Caller, in WinmodInput) (*WinmodRun, error) {
	if s.catalog == nil || s.gate == nil {
		return nil, apperr.Unavailable("winmod_unavailable", "Windows modules are not available on this server.")
	}
	a, ok := s.catalog.Lookup(in.Action)
	if !ok {
		return nil, apperr.NotFound()
	}
	// A native action (ADR-0073 as amended by ADR-0081) is a job whose script
	// names a handler built into the agent; everything else about it is a
	// script action's.
	shell, body := a.ShellName(), a.Script
	if a.IsNative() {
		shell, body = agentproto.ShellNative, a.Native
	}
	if a.NeedsEscrow && s.escrow == nil {
		return nil, apperr.Unavailable("keystore_unavailable", "The keystore is not available on this server.")
	}
	chk, err := a.Validate(in.Params)
	if err != nil {
		return nil, err
	}
	// The housekeeping close the server sends on its own (Hyper-V: marks a journal entry a person already closed, starts no
	// work) needs neither the typed confirmation nor a step-up: the person gave both when they closed the record.
	housekeeping := c.IsSystem() && a.Control == winmod.ControlClose && bytes.Contains(chk.Params, []byte(`"housekeeping":true`))
	if a.NeedsConfirm() && !housekeeping {
		f := apperr.Fields{}
		f.Check(in.Confirm == a.ConfirmText(chk.Subject), "confirm", "Confirm the action by sending exactly: "+a.ConfirmText(chk.Subject))
		if err := f.Err(); err != nil {
			return nil, err
		}
	}
	if len(chk.Secrets) > 0 && s.sealer == nil {
		return nil, apperr.Unavailable("winmod_unavailable", "Secrets cannot be sealed on this server.")
	}
	if a.NeedsStepUp() && !housekeeping && s.stepUp == nil {
		return nil, apperr.Conflict("step_up_required", "This action needs step-up authentication (ADR-0055), which is not available yet.")
	}
	if needsGate(a) && s.operations == nil {
		// An action of a Hyper-V operation never runs without the failure-safety gate.
		return nil, apperr.Unavailable("operations_unavailable", "Hyper-V operations are not available on this server.")
	}
	for name := range in.Inject {
		if !strings.HasPrefix(name, "_") {
			return nil, fmt.Errorf("jobs: the injected parameter %q is not server-only", name)
		}
	}
	if in.Inputs != nil && len(a.Inputs) == 0 {
		return nil, fmt.Errorf("jobs: %s declares no inputs", a.Name)
	}
	if chk.Params, err = mergeInjected(chk.Params, in.Inject); err != nil {
		return nil, err
	}
	rec := winmodRecord{Module: string(a.Module), Action: a.Name, Version: a.Version, ScriptSHA256: agentproto.HashScript(body),
		Subject: chk.Subject, Files: fileRefs(a), KeepSeconds: int(a.Keep.Seconds()), Automatic: in.Automatic, Operation: a.Operation}
	for name := range chk.Secrets {
		rec.Secrets = append(rec.Secrets, name)
	}
	slices.Sort(rec.Secrets)
	recJSON, err := json.Marshal(rec)
	if err != nil {
		return nil, err
	}
	ttl := winmodWait
	if a.Wait > 0 {
		ttl = a.Wait
	}
	if len(rec.Secrets) > 0 {
		ttl = min(ttl, winmodSecretWait)
	}
	lane := ""
	var needs []string
	if a.Quick {
		// An agent that predates the native quick lane refuses the payload,
		// so the job waits for one that lists the capability.
		lane = agentproto.LaneQuick
		needs = []string{agentproto.CapJobNativeLane}
	}
	// The module's own capabilities: a job of the action goes only to an agent that lists them.
	needs = append(needs, a.Requires...)
	if len(a.Files) > 0 {
		needs = append(needs, agentproto.CapJobFilesScript)
	}
	if len(a.Inputs) > 0 {
		needs = append(needs, agentproto.CapJobInputs)
	}
	platforms := agentproto.ShellPlatforms(shell)
	if a.Platform != "" {
		platforms = []string{a.Platform}
	}
	gated := needsGate(a)
	var inputTarget target
	var (
		opReq      winmod.OperationRequest
		opChk      winmod.OperationCheck
		needStepUp = a.NeedsStepUp() && !housekeeping
	)
	sp := &spec{id: uuid.New(), lane: lane, alsoRequires: needs,
		kind: KindWinmod, name: a.Label, shell: shell, body: body, args: []string{}, params: chk.Params,
		timeout: a.Timeout, auditAction: "winmod." + a.Name, winmod: recJSON, ttl: ttl,
		details: map[string]any{"module": string(a.Module), "action": a.Name, "version": a.Version, "params": chk.Audit,
			"sensitive": a.Sensitive, "destructive": a.Destructive, "confirmed": a.NeedsConfirm(), "stepUp": a.NeedsStepUp(), "automatic": in.Automatic},
		files: a.JobFiles(), inputs: inputSlots(a),
		inserted: func(ctx context.Context, tx pgx.Tx, jobID uuid.UUID, expires time.Time) error {
			for name, value := range chk.Secrets {
				sealed, err := s.sealer.Seal([]byte(value), winmodAAD(jobID, name))
				if err != nil {
					return err
				}
				if _, err := tx.Exec(ctx, `INSERT INTO winmod_job_secrets (job_id, name, sealed, expires_at) VALUES ($1, $2, $3, $4)`,
					jobID, name, sealed, expires); err != nil {
					return err
				}
			}
			if in.Inputs != nil {
				if err := in.Inputs(ctx, tx, JobInputOwner{Job: jobID, Organization: inputTarget.org, Site: inputTarget.site, Device: inputTarget.id}); err != nil {
					return err
				}
			}
			if gated {
				return s.operations.RecordOperation(ctx, tx, opReq, opChk, jobID)
			}
			return nil
		},
	}
	r := rule{perm: a.Permission, verb: "use " + a.Label, platforms: platforms, runsOn: "Module actions run on", what: "module actions", requires: needs}
	// The organization's credential key is made, the first time, in a transaction of its own that appends to the
	// audit chain. Inside the job's transaction that would wait for the chain's lock, which the transaction may
	// already hold (a change it opened), so the key is made first. An error here is left for prepareWinmod to report.
	if a.SealsCredential && s.credKeys != nil {
		var org uuid.UUID
		if s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT organization_id FROM devices WHERE id = $1`, in.DeviceID).Scan(&org)
		}) == nil {
			_, _, _ = s.credKeys.CredentialKey(ctx, org)
		}
	}
	// F1 two-phase switch-over (ADR-0117): before a planned replica switch-over raises the virtual machine on the replica
	// host, the server takes its OWN fresh read of the primary (the source host) and refuses unless that read settles. The
	// switch-over's own preflight (switchOrder) then judges the fresh, server-ingested snapshot via readReplicaHost; the
	// server never relies on a client-triggered read, and never falls through to a stale one.
	if isReplicaSwitchOver(a.Name, chk.Params) {
		if err := s.confirmPrimaryForSwitchOver(ctx, c, a, in.DeviceID, chk.Params); err != nil {
			return nil, err
		}
	}
	// The unplanned failover (ADR-0115 section 6.2) takes the same read with the opposite verdict: it starts only if the read of the primary is
	// never delivered.
	if a.Name == actionReplicaUnplanned {
		if err := s.confirmPrimaryDown(ctx, c, a, in.DeviceID, chk.Params, in.Acks); err != nil {
			return nil, err
		}
	}
	job, err := s.create(ctx, c, 1, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		ts, err := s.targets(ctx, tx, c, []uuid.UUID{in.DeviceID}, r)
		if err != nil {
			return nil, err
		}
		for _, t := range ts {
			inputTarget = t
			// A module that is off, or an organization outside the
			// development scope, is not found (ADR-0073's 404 rule).
			if !s.gate.Allowed(ctx, t.org, t.site, a.Module) {
				return nil, apperr.NotFound()
			}
			// A parameter that asks for more than the action's own
			// permission gives needs its own.
			for _, p := range a.Params {
				if _, sent := chk.Audit[p.Name]; sent && p.Needs != "" && !c.Can(p.Needs, rbac.Site(t.org, t.site)) {
					return nil, apperr.Forbidden()
				}
			}
			if s.approvals != nil {
				if err := s.approvals.CheckWinmod(ctx, tx, c, t.org, t.id, a, chk.Params); err != nil {
					return nil, err
				}
			}
			if a.NeedsEscrow {
				// The verified-escrow gate, first half: no job for a computer
				// whose key could not be escrowed and checked (ADR-0081 section 5).
				if err := s.escrow.EnableReady(ctx, t.org, t.id); err != nil {
					return nil, err
				}
			}
			if a.SubjectIsDeviceName && !strings.EqualFold(strings.TrimSpace(chk.Subject), strings.TrimSpace(t.name)) {
				return nil, apperr.Invalid("confirm", "The name typed is not the computer's name.")
			}
			if s.placement != nil {
				if err := s.placement.CheckPlacement(ctx, t.org, t.id, a); err != nil {
					return nil, err
				}
			}
			if a.Guard != nil {
				var plain map[string]any
				if err := json.Unmarshal(chk.Params, &plain); err != nil {
					return nil, err
				}
				if err := a.Guard(snapshotLookup(ctx, tx, t.id, time.Now()), plain); err != nil {
					return nil, err
				}
			}
			if a.EndsVM && s.vmGuard != nil {
				var plain map[string]any
				if err := json.Unmarshal(chk.Params, &plain); err != nil {
					return nil, err
				}
				if id, _ := plain["vmId"].(string); id != "" {
					if err := s.vmGuard(ctx, tx, t.id, strings.ToLower(id), a.Name); err != nil {
						return nil, err
					}
				}
			}
			// The device-change gate, for every module: a write a module registered (changes.RegisterWrites with
			// KindWinmod and the action's name) is refused while the computer has an open change or a Hyper-V
			// operation (revert_pending, hyperv_operation_open), except a pair's send's own receive. Reads, the control actions and
			// unregistered actions pass.
			// An action that opens a change records it here, in the job's transaction, after the gate.
			var ref *ChangeRef
			if a.Change != nil {
				if s.changes == nil {
					return nil, apperr.Unavailable("changes_unavailable", "Changes that can be put back are not available on this server.")
				}
				if ref, err = winmodChangeRef(a, chk.Params); err != nil {
					return nil, err
				}
			}
			if err := s.gateChange(winmod.WithOwnReceive(ctx, winmod.OwnReceive(a, chk.Params)), tx, c, t.id, KindWinmod, a.Name, ref); err != nil {
				return nil, err
			}
			if a.OneAtATime != "" {
				if err := s.checkOneAtATime(ctx, tx, t.id, a); err != nil {
					return nil, err
				}
			}
			if gated {
				// The failure-safety gate (ADR-0099 section 14): the preflight runs here, before any job exists, and
				// its server-only parameters are added before the job is signed.
				var plain map[string]any
				dec := json.NewDecoder(bytes.NewReader(chk.Params))
				dec.UseNumber()
				if err := dec.Decode(&plain); err != nil {
					return nil, err
				}
				opReq = winmod.OperationRequest{Caller: c, Device: winmod.OperationDevice{ID: t.id, Org: t.org, Site: t.site, Name: t.name, Accepts: t.accepts},
					Action: a, Params: plain, Acks: in.Acks}
				if opChk, err = s.operations.CheckOperation(ctx, tx, opReq); err != nil {
					return nil, err
				}
				if sp.params, err = mergeInjected(chk.Params, opChk.Inject); err != nil {
					return nil, err
				}
				if err := s.addGateSecrets(chk, sp, opChk.Secrets); err != nil {
					return nil, err
				}
				needStepUp = needStepUp || opChk.StepUp
			}
		}
		if needStepUp {
			if s.stepUp == nil {
				return nil, apperr.Conflict("step_up_required", "This action needs step-up authentication (ADR-0055), which is not available yet.")
			}
			if err := s.stepUp.VerifyStepUp(ctx); err != nil {
				return nil, err
			}
		}
		// The module's own preparation runs last: after the step-up, so that what it reads for the job (a sealed key)
		// is never read for a request that was going to be refused.
		if a.Prepare != nil || a.SealsCredential {
			for _, t := range ts {
				if err := s.prepareWinmod(ctx, tx, c, t, a, chk, sp); err != nil {
					return nil, err
				}
			}
		}
		return ts, nil
	})
	if err != nil {
		return nil, err
	}
	if len(job.Runs) != 1 {
		return nil, fmt.Errorf("jobs: a winmod job has %d runs", len(job.Runs))
	}
	return &WinmodRun{JobID: job.ID, RunID: job.Runs[0].ID, Action: a.Name, Status: job.Runs[0].Status, ExpiresAt: job.ExpiresAt, Generated: chk.Generated}, nil
}

// addGateSecrets adds the secrets the operation gate gave to the job's own: sealed when the job is inserted, listed in its
// record so that delivery expects them, and the job waits no longer than a secret may.
func (s *Service) addGateSecrets(chk *winmod.Checked, sp *spec, secrets map[string]string) error {
	if len(secrets) == 0 {
		return nil
	}
	if s.sealer == nil {
		return apperr.Unavailable("winmod_unavailable", "Secrets cannot be sealed on this server.")
	}
	if chk.Secrets == nil {
		chk.Secrets = map[string]string{}
	}
	for k, v := range secrets {
		if _, taken := chk.Secrets[k]; taken {
			return fmt.Errorf("jobs: the gate's secret %q is a parameter's", k)
		}
		chk.Secrets[k] = v
	}
	var rec winmodRecord
	if err := json.Unmarshal(sp.winmod, &rec); err != nil {
		return err
	}
	rec.Secrets = rec.Secrets[:0]
	for name := range chk.Secrets {
		rec.Secrets = append(rec.Secrets, name)
	}
	slices.Sort(rec.Secrets)
	var err error
	sp.winmod, err = json.Marshal(rec)
	sp.ttl = min(sp.ttl, winmodSecretWait)
	return err
}

// inputSlots stand for an action's declared inputs when the signed size is estimated: each at its longest.
func inputSlots(a winmod.Action) []agentproto.JobInput {
	var out []agentproto.JobInput
	for _, name := range a.Inputs {
		out = append(out, agentproto.JobInput{Name: name, SHA256: strings.Repeat("f", 64), Size: 1 << 62})
	}
	return out
}

// fileRefs are the pins of an action's support files.
func fileRefs(a winmod.Action) []winmodFileRef {
	var out []winmodFileRef
	for _, f := range a.JobFiles() {
		out = append(out, winmodFileRef{Name: f.Name, SHA256: f.SHA256})
	}
	return out
}

func winmodAAD(job uuid.UUID, name string) []byte {
	return []byte("easyrmm:winmod:" + job.String() + ":" + name)
}

// winmodDeliver is what a winmod job needs at delivery: the script must be
// the one the job pinned, and each secret is unsealed, deleted and placed
// in the params for this one delivery. A secret that is already gone fails
// the delivery: a password is never held waiting.
func (s *Service) winmodDeliver(ctx context.Context, tx pgx.Tx, jobID uuid.UUID, p *agentproto.JobPayload, rec json.RawMessage) error {
	var m winmodRecord
	if err := json.Unmarshal(rec, &m); err != nil {
		return err
	}
	if agentproto.HashScript(p.Script) != m.ScriptSHA256 {
		return errWinmodPin
	}
	if len(m.Files) > 0 {
		a, ok := s.catalog.Lookup(m.Action)
		if !ok {
			return errWinmodPin
		}
		files := a.JobFiles()
		if len(files) != len(m.Files) {
			return errWinmodPin
		}
		for i, f := range files {
			if f.Name != m.Files[i].Name || f.SHA256 != m.Files[i].SHA256 {
				return errWinmodPin
			}
		}
		p.Files = files
	}
	// The large inputs stored for this job (WP-M2's StoreJobInput, in the job's creating transaction), only for an
	// action that declares them: the agent fetches them for this run alone.
	if a, ok := s.catalog.Lookup(m.Action); ok && len(a.Inputs) > 0 {
		ins, err := s.JobInputs(ctx, tx, jobID)
		if err != nil {
			return err
		}
		p.Inputs = ins
	}
	if len(m.Secrets) == 0 {
		return nil
	}
	rows, err := tx.Query(ctx, `DELETE FROM winmod_job_secrets WHERE job_id = $1 AND expires_at > now() RETURNING name, sealed`, jobID)
	if err != nil {
		return err
	}
	defer rows.Close()
	values := map[string]any{}
	for rows.Next() {
		var name, sealed string
		if err := rows.Scan(&name, &sealed); err != nil {
			return err
		}
		if s.sealer == nil {
			return errSecretGone
		}
		v, err := s.sealer.Open(sealed, winmodAAD(jobID, name))
		if err != nil {
			return err
		}
		values[name] = string(v)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if len(values) != len(m.Secrets) {
		return errSecretGone
	}
	merged := map[string]any{}
	dec := json.NewDecoder(bytes.NewReader(p.Params))
	dec.UseNumber()
	if err := dec.Decode(&merged); err != nil {
		return err
	}
	for k, v := range values {
		merged[k] = v
	}
	out, err := winmod.MarshalParams(merged)
	if err != nil {
		return err
	}
	p.Params = out
	return nil
}

// refuseDelivery ends a run the server will not send, with the reason.
func refuseDelivery(ctx context.Context, tx pgx.Tx, run uuid.UUID, status, reason string) error {
	_, err := tx.Exec(ctx, `UPDATE job_runs SET status = $2, finished_at = now(), error = $3 WHERE id = $1`, run, status, reason)
	return err
}

// scrubOutput empties a winmod run's raw output without marking it removed:
// the typed result stands for it.
const scrubOutput = `stdout = '', stderr = '', stdout_truncated = false, stderr_truncated = false, output_stored_at = NULL`

// recordWinmod keeps what a finished winmod run reported: the typed result,
// not the text. A job that is not a winmod job is left alone (handled is
// false). A result that is not one valid line of the sent version and
// schema fails the run; the raw output stays for job.view_sensitive. A job
// that held a secret keeps no raw output at all, as the secret's value is
// unknown here to be removed from it.
func (s *Service) recordWinmod(ctx context.Context, tx pgx.Tx, device, run uuid.UUID, status, stdout string) (handled bool, err error) {
	var (
		kind      string
		rec       []byte
		org, site uuid.UUID
		jobID     uuid.UUID
		params    []byte
	)
	if err := tx.QueryRow(ctx, `SELECT j.kind, coalesce(j.winmod, 'null'::jsonb), r.organization_id, r.site_id, j.id, coalesce(j.params, 'null'::jsonb)
		FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE r.id = $1`, run).Scan(&kind, &rec, &org, &site, &jobID, &params); err != nil {
		return false, err
	}
	if kind != KindWinmod {
		return false, nil
	}
	var m winmodRecord
	if err := json.Unmarshal(rec, &m); err != nil {
		return true, err
	}
	hadSecret := len(m.Secrets) > 0
	const generic = "The action did not finish; its output is not kept because the request held a secret."
	var kept map[string]any
	audited := func(ok bool, count int, code string) error {
		d := map[string]any{"module": m.Module, "action": m.Action, "version": m.Version, "ok": ok, "count": count}
		for k, v := range kept {
			d[k] = v
		}
		if code != "" {
			d["error"] = code
		}
		if m.Automatic {
			d["automatic"] = true
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: audit.SystemActor("winmod"), Action: "winmod." + m.Action + ".result", Outcome: audit.Success,
			OrganizationID: org, SiteID: site, DeviceID: device, TargetType: "job_run", TargetID: run.String(), Details: d,
		})
	}
	fail := func(msg, code string) (bool, error) {
		if hadSecret {
			msg = generic
			if _, err := tx.Exec(ctx, `UPDATE job_runs SET `+scrubOutput+` WHERE id = $1`, run); err != nil {
				return true, err
			}
		}
		if _, err := tx.Exec(ctx, `UPDATE job_runs SET status = 'failed', error = $2 WHERE id = $1`, run, truncateRunes(msg, agentproto.MaxJobError)); err != nil {
			return true, err
		}
		return true, audited(false, 0, code)
	}
	if status != StatusSucceeded {
		if hadSecret {
			if _, err := tx.Exec(ctx, `UPDATE job_runs SET `+scrubOutput+`, error = CASE WHEN error <> '' THEN $2 ELSE error END WHERE id = $1`, run, generic); err != nil {
				return true, err
			}
		}
		return true, nil
	}
	var a winmod.Action
	ok := false
	if s.catalog != nil {
		a, ok = s.catalog.Lookup(m.Action)
	}
	if !ok || a.Version != m.Version {
		return fail("The server no longer has the version of the action that was sent.", "unknown_action")
	}
	res, err := a.ParseResult(stdout)
	if err != nil {
		s.log.Warn("jobs: a winmod result was refused", "run", run, "device", device, "action", m.Action)
		return fail("The script finished, but its output was not a valid result of the version the server sent.", "bad_result")
	}
	// The typed result and the hooks run in a savepoint: a hook that refuses the result (a RefusedError) leaves
	// nothing of it behind, and the run ends failed with the reason, so the agent gets a final answer.
	sp, err := tx.Begin(ctx)
	if err != nil {
		return true, err
	}
	if err := s.keepWinmodResult(ctx, sp, a, res, WinmodResultEvent{Action: a, RunID: run, JobID: jobID, DeviceID: device, OrgID: org, SiteID: site, Stdout: stdout, Params: params}, m); err != nil {
		_ = sp.Rollback(ctx)
		var refused *RefusedError
		if errors.As(err, &refused) {
			s.log.Warn("jobs: a winmod result was refused by its module", "run", run, "device", device, "action", m.Action, "reason", refused.Reason)
			return fail("The script finished, but the server refused its result: "+refused.Reason, "result_refused")
		}
		return true, err
	}
	if err := sp.Commit(ctx); err != nil {
		return true, err
	}
	if res.OK {
		kept = auditedFields(a, res.Data)
	}
	if _, err := tx.Exec(ctx, `UPDATE job_runs SET `+scrubOutput+` WHERE id = $1`, run); err != nil {
		return true, err
	}
	if !res.OK {
		if _, err := tx.Exec(ctx, `UPDATE job_runs SET status = 'failed', error = $2 WHERE id = $1`, run,
			truncateRunes(res.Error.Code+": "+res.Error.Message, agentproto.MaxJobError)); err != nil {
			return true, err
		}
	}
	return true, audited(res.OK, res.Count, "")
}

// keepWinmodResult stores a winmod run's typed result and its snapshot, then runs the modules' hooks on it.
func (s *Service) keepWinmodResult(ctx context.Context, tx pgx.Tx, a winmod.Action, res *winmod.Result, ev WinmodResultEvent, m winmodRecord) error {
	var data, errJSON []byte
	if res.OK {
		data = res.Data
	} else {
		var err error
		if errJSON, err = json.Marshal(res.Error); err != nil {
			return err
		}
	}
	if _, err := tx.Exec(ctx, `INSERT INTO winmod_run_results (run_id, organization_id, site_id, device_id, module, action, version, ok, sensitive, data, error)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) ON CONFLICT (run_id) DO NOTHING`,
		ev.RunID, ev.OrgID, ev.SiteID, ev.DeviceID, m.Module, m.Action, m.Version, res.OK, a.Sensitive, nullJSON(data), nullJSON(errJSON)); err != nil {
		return err
	}
	if err := keepSnapshot(ctx, tx, a, ev.DeviceID, ev.Params, res, s.now()); err != nil {
		return err
	}
	ev.Result = res
	for _, h := range s.winmodHooks {
		if err := h(ctx, tx, ev); err != nil {
			return err
		}
	}
	return nil
}

// keepSnapshot stores a successful snapshot read's typed result for its
// device, action and parameters, replacing an older one; a successful action
// that changes the module's state drops the module's snapshots of the device
// instead (ADR-0073 section 5). A failed run changes nothing.
func keepSnapshot(ctx context.Context, tx pgx.Tx, a winmod.Action, device uuid.UUID, params []byte, res *winmod.Result, now time.Time) error {
	if !res.OK {
		return nil
	}
	if a.Changes {
		if len(a.Invalidates) > 0 {
			_, err := tx.Exec(ctx, `DELETE FROM windows_module_snapshots WHERE device_id = $1 AND module = $2 AND action = ANY($3)`,
				device, string(a.Module), a.Invalidates)
			return err
		}
		_, err := tx.Exec(ctx, `DELETE FROM windows_module_snapshots WHERE device_id = $1 AND module = $2`, device, string(a.Module))
		return err
	}
	if a.Freshness <= 0 {
		return nil
	}
	key, err := winmod.ParamsKey(params)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
		VALUES ($1, $2, $3, $4, $5, $6, $7)
		ON CONFLICT (device_id, action, params_hash) DO UPDATE SET taken_at = excluded.taken_at, sensitive = excluded.sensitive, data = excluded.data
		WHERE windows_module_snapshots.taken_at <= excluded.taken_at`,
		device, string(a.Module), a.Name, key, now, a.Sensitive, []byte(res.Data))
	return err
}

// WinmodResult is a run's typed result for a person.
type WinmodResult struct {
	RunID      uuid.UUID  `json:"runId"`
	DeviceID   uuid.UUID  `json:"deviceId"`
	Action     string     `json:"action"`
	Version    int        `json:"version"`
	Status     string     `json:"status"`
	Error      string     `json:"error,omitempty"`
	FinishedAt *time.Time `json:"finishedAt"`
	// OK, Data and Failure are set once the run reported a typed result.
	OK      *bool           `json:"ok,omitempty"`
	Data    json.RawMessage `json:"data,omitempty"`
	Failure json.RawMessage `json:"failure,omitempty"`
}

// ReadWinmodResult returns a winmod run's typed result. It needs the
// action's permission on the device and, for a sensitive result, the
// action's view-sensitive permission; anything else is not found.
func (s *Service) ReadWinmodResult(ctx context.Context, c access.Caller, run uuid.UUID) (*WinmodResult, error) {
	if s.catalog == nil {
		return nil, apperr.NotFound()
	}
	var (
		out       = &WinmodResult{RunID: run}
		org, site uuid.UUID
		rec       []byte
	)
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT r.device_id, r.organization_id, r.site_id, r.status, r.error, r.finished_at, j.winmod
			FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE r.id = $1 AND j.kind = 'winmod'`, run).
			Scan(&out.DeviceID, &org, &site, &out.Status, &out.Error, &out.FinishedAt, &rec)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		var m winmodRecord
		if err := json.Unmarshal(rec, &m); err != nil {
			return err
		}
		a, ok := s.catalog.Lookup(m.Action)
		if !ok || !c.Can(a.Permission, rbac.Site(org, site)) {
			return apperr.NotFound()
		}
		out.Action, out.Version = m.Action, m.Version
		if a.Sensitive && !c.Can(a.SensitivePermission, rbac.Site(org, site)) {
			return apperr.NotFound()
		}
		var ok2 bool
		var data, failure []byte
		err = tx.QueryRow(ctx, `SELECT ok, data, error FROM winmod_run_results WHERE run_id = $1`, run).Scan(&ok2, &data, &failure)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		out.OK, out.Data, out.Failure = &ok2, withhold(a, data), failure
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// withhold drops the fields an action keeps for the server's own use (Action.Withheld) from its result before it is served.
func withhold(a winmod.Action, data []byte) []byte {
	if len(a.Withheld) == 0 || len(data) == 0 {
		return data
	}
	var all map[string]json.RawMessage
	if json.Unmarshal(data, &all) != nil {
		return nil
	}
	for _, w := range a.Withheld {
		delete(all, w)
	}
	out, err := json.Marshal(all)
	if err != nil {
		return nil
	}
	return out
}

// maxAuditField is the longest value copied from a result into its audit row.
const maxAuditField = 4000

// auditedFields takes the fields an action asks to keep in the audit row from
// its result's data: text and numbers only, cut to maxAuditField characters.
func auditedFields(a winmod.Action, data []byte) map[string]any {
	if len(a.AuditFromResult) == 0 || len(data) == 0 {
		return nil
	}
	var all map[string]any
	if err := json.Unmarshal(data, &all); err != nil {
		return nil
	}
	out := map[string]any{}
	for _, name := range a.AuditFromResult {
		switch v := all[name].(type) {
		case string:
			out[name] = truncateRunes(v, maxAuditField)
		case float64:
			out[name] = v
		}
	}
	return out
}

// checkOneAtATime refuses a second action of an action's OneAtATime group while
// one is queued (and not expired) or running on the computer. The lock is held
// to the end of the transaction, so two requests at once cannot both pass.
func (s *Service) checkOneAtATime(ctx context.Context, tx pgx.Tx, device uuid.UUID, a winmod.Action) error {
	var names []string
	if s.catalog != nil {
		for _, x := range s.catalog.Actions() {
			if x.OneAtATime == a.OneAtATime {
				names = append(names, x.Name)
			}
		}
	}
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, device.String()+"|"+a.OneAtATime); err != nil {
		return err
	}
	var busy bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM job_runs r JOIN jobs j ON j.id = r.job_id
		WHERE r.device_id = $1 AND j.kind = $2 AND j.winmod->>'action' = ANY($3)
		  AND (r.status IN ('sent', 'running') OR (r.status = 'queued' AND r.expires_at > now())))`,
		device, KindWinmod, names).Scan(&busy); err != nil {
		return err
	}
	if busy && a.BusyCode != "" {
		return apperr.Conflict(a.BusyCode, a.BusyMessage)
	}
	if busy {
		return apperr.Conflict("busy", "Another change of this kind is still running on this computer. Wait for it to finish; a large folder can take hours.")
	}
	return nil
}

// snapshotLookup reads a device's stored snapshot of a read action that takes
// no parameters, for an action's Guard.
func snapshotLookup(ctx context.Context, tx pgx.Tx, device uuid.UUID, now time.Time) winmod.SnapshotLookup {
	return func(action string, maxAge time.Duration) (json.RawMessage, bool) {
		var taken time.Time
		var data []byte
		if err := tx.QueryRow(ctx, `SELECT taken_at, data FROM windows_module_snapshots
			WHERE device_id = $1 AND action = $2 AND params_hash = ''`, device, action).Scan(&taken, &data); err != nil {
			return nil, false
		}
		if now.Sub(taken) > maxAge {
			return nil, false
		}
		return data, true
	}
}

// winmodChangeRef is the change an action opens: the request's operation ID and window, and its specification.
func winmodChangeRef(a winmod.Action, params json.RawMessage) (*ChangeRef, error) {
	opID, window, spec, sha, err := winmod.ChangeSpecOf(params, a.Change.Ignore...)
	if err != nil {
		return nil, apperr.Invalid(winmod.ParamOpID, "The operation ID is not valid.")
	}
	return &ChangeRef{OpID: opID, Module: a.Change.Module, RoundTrip: a.Change.RoundTrip, WindowSeconds: window,
		Spec: spec, SpecSha: sha, NeedPreview: a.Change.NeedPreview}, nil
}

// CredentialKeys gives the organization's active credential key, the one an agent seals a secret to (WP-K).
type CredentialKeys interface {
	// CredentialKey returns the key's ID and its public half. It refuses while the organization has no key and the
	// keystore cannot make one.
	CredentialKey(ctx context.Context, org uuid.UUID) (id uuid.UUID, public []byte, err error)
}

// SetCredentialKeys gives the service the credential keys that actions which SealsCredential need.
func (s *Service) SetCredentialKeys(k CredentialKeys) { s.credKeys = k }

// prepareWinmod adds what the server adds to one target's request before it is signed: the credential key for an
// action that seals a secret, and what the action's own Prepare asks for (server-only parameters, secrets).
func (s *Service) prepareWinmod(ctx context.Context, tx pgx.Tx, c access.Caller, t target, a winmod.Action, chk *winmod.Checked, sp *spec) error {
	inject := map[string]any{}
	if a.SealsCredential {
		if s.credKeys == nil {
			return apperr.Unavailable("keystore_unavailable", "The keystore is not available on this server.")
		}
		id, pub, err := s.credKeys.CredentialKey(ctx, t.org)
		if err != nil {
			return err
		}
		inject[winmod.ParamCredentialKey] = map[string]any{"id": id.String(), "org": t.org.String(), "publicKey": base64.StdEncoding.EncodeToString(pub)}
	}
	if a.Prepare != nil {
		var plain map[string]any
		dec := json.NewDecoder(bytes.NewReader(chk.Params))
		dec.UseNumber()
		if err := dec.Decode(&plain); err != nil {
			return err
		}
		p, err := a.Prepare(ctx, tx, winmod.PrepareRequest{Caller: c, Action: a, Params: plain, Job: sp.id,
			Device: winmod.OperationDevice{ID: t.id, Org: t.org, Site: t.site, Name: t.name, Accepts: t.accepts}})
		if err != nil {
			return err
		}
		if p != nil {
			for k, v := range p.Inject {
				inject[k] = v
			}
			for k, v := range p.Secrets {
				if chk.Secrets == nil {
					chk.Secrets = map[string]string{}
				}
				chk.Secrets[k] = v
			}
		}
	}
	if len(chk.Secrets) > 0 && s.sealer == nil {
		return apperr.Unavailable("winmod_unavailable", "Secrets cannot be sealed on this server.")
	}
	if len(chk.Secrets) > 0 {
		sp.ttl = min(sp.ttl, winmodSecretWait)
	}
	var err error
	if sp.params, err = mergeInjected(sp.params, inject); err != nil {
		return err
	}
	// The record lists the secrets so that delivery knows how many to expect.
	var rec winmodRecord
	if err := json.Unmarshal(sp.winmod, &rec); err != nil {
		return err
	}
	rec.Secrets = rec.Secrets[:0]
	for name := range chk.Secrets {
		rec.Secrets = append(rec.Secrets, name)
	}
	slices.Sort(rec.Secrets)
	sp.winmod, err = json.Marshal(rec)
	return err
}
