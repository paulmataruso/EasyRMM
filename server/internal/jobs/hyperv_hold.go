package jobs

import (
	"context"
	"encoding/json"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/scriptlib"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The Hyper-V reboot hold (ADR-0099 section 14, rule 4). While a Hyper-V operation is open on a computer, a run that
// would restart it, shut it down, stop a Hyper-V service or run an installer is held back: claim keeps it queued, and
// when the hold ends it does not run by itself.

// HeldExitCode is what the host's own check exits with when a Hyper-V operation holds the computer (contract section 0).
const HeldExitCode = 3

// hvServices are the services whose stop or restart is held (a hold covers VMMS jobs, BITS transfers and clusters).
var hvServices = []string{"vmms", "vmcompute", "clussvc", "bits", "winmgmt"}

// heldByHyperV says whether a job of this spec is of a kind the hold keeps back: a restart or shutdown, a stop or
// restart of one of the Hyper-V services, a software run (installers can restart), or a script whose text restarts the
// computer or stops one of the services.
func heldByHyperV(sp *spec) bool {
	if sp.changeControl {
		return false
	}
	switch sp.kind {
	case KindSoftware:
		return true
	case KindMaintenance:
		if sp.maintenance == nil {
			return false
		}
		switch sp.maintenance.Action {
		case MaintRestart, MaintShutdown:
			return true
		case MaintServiceStop, MaintServiceRestart:
			svc := strings.ToLower(strings.TrimSuffix(strings.ToLower(sp.maintenance.Service), ".service"))
			for _, h := range hvServices {
				if svc == h {
					return true
				}
			}
		}
		return false
	case KindWinmod, KindRegistryQuery, KindRegistryChange, KindEventlogQuery, KindEventlogManage:
		return false
	}
	return sp.body != "" && (scriptlib.RestartsComputer(sp.body) || scriptlib.StopsHyperVServices(sp.body))
}

// heldDeviceSQL says a hold is live on the run's device: an open record that holds it, as host or peer. r is the run.
const heldDeviceSQL = `EXISTS (SELECT 1 FROM hyperv_operations o WHERE o.hold AND o.settled_at IS NULL
	AND (o.device_id = r.device_id OR r.device_id = ANY (o.peer_device_ids)))`

// notHeldSQL lets a run through claim: it is not of a held kind, or no hold is live and it was not kept back as a
// one-off (a one-off that was held waits for Run now). r and j are the run and job of the candidate.
const notHeldSQL = `NOT (j.hv_held AND (` + heldDeviceSQL + `
	OR (r.held_at IS NOT NULL AND r.held_confirmed_at IS NULL AND NOT r.held_window)))`

// heldRunSQL is true for a queued run r2 of job j2 that claim kept back and nobody confirmed: it blocks nothing queued
// behind it.
const heldRunSQL = `(j2.hv_held AND r2.held_at IS NOT NULL AND r2.held_confirmed_at IS NULL)`

// markHeldRuns stamps the queued runs of held kinds that a live hold keeps back, so that they never go by themselves
// once the hold ends (a one-off run waits for Run now; a run of a window expires at the window's end).
func markHeldRuns(ctx context.Context, tx pgx.Tx, device uuid.UUID) error {
	_, err := tx.Exec(ctx, `UPDATE job_runs r SET held_at = now() FROM jobs j
		WHERE r.device_id = $1 AND r.status = 'queued' AND r.held_at IS NULL AND j.id = r.job_id AND j.hv_held
		  AND `+heldDeviceSQL, device)
	return err
}

// RunNow lets a held one-off run go: the person has seen that the hold is over, or chose to run during it. It never
// overrides a live hold on a restart: claim still keeps the run back while the hold is live, unless the person
// released the hold first.
func (s *Service) RunNow(ctx context.Context, c access.Caller, run uuid.UUID) error {
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var device, org, site uuid.UUID
		var jobKind, status string
		var heldAt *string
		err := tx.QueryRow(ctx, `SELECT r.device_id, r.organization_id, r.site_id, j.kind, r.status, r.held_at::text
			FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE r.id = $1 AND j.hv_held FOR UPDATE OF r`, run).Scan(&device, &org, &site, &jobKind, &status, &heldAt)
		if err != nil {
			return apperr.NotFound()
		}
		if status != StatusQueued || heldAt == nil {
			return apperr.Conflict("not_held", "This run is not waiting for confirmation.")
		}
		if !c.Can(rbac.PermJobManage, rbac.Site(org, site)) {
			return apperr.Forbidden()
		}
		if _, err := tx.Exec(ctx, `UPDATE job_runs SET held_confirmed_at = now() WHERE id = $1`, run); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "device.held_run_confirmed", Outcome: audit.Success,
			OrganizationID: org, SiteID: site, DeviceID: device, TargetType: "job_run", TargetID: run.String(), Details: map[string]any{"jobKind": jobKind}})
	})
}

// expiredHeld raises the alert for a held run that expired, and for one the host's own check refused: the owner of
// the job and the device's notification channel are told through the alert and its audit row.
func (s *Service) expiredHeld(ctx context.Context, tx pgx.Tx) error {
	rows, err := tx.Query(ctx, `SELECT r.id, r.device_id, r.organization_id, r.site_id, r.held_window, j.script_name
		FROM job_runs r JOIN jobs j ON j.id = r.job_id
		WHERE r.status = 'expired' AND r.held_at IS NOT NULL AND r.finished_at > now() - interval '10 minutes'
		  AND NOT EXISTS (SELECT 1 FROM alerts a WHERE a.device_id = r.device_id AND a.kind = 'hyperv_held_run' AND a.subject = r.id::text)`)
	if err != nil {
		return err
	}
	type held struct {
		run, device, org, site uuid.UUID
		window                 bool
		name                   string
	}
	var all []held
	for rows.Next() {
		var h held
		if err := rows.Scan(&h.run, &h.device, &h.org, &h.site, &h.window, &h.name); err != nil {
			rows.Close()
			return err
		}
		all = append(all, h)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	for _, h := range all {
		reason := "held_past_window"
		text := "\"" + h.name + "\" was held by a Hyper-V operation until its window ended, so it did not run."
		if !h.window {
			reason = "held_expired"
			text = "\"" + h.name + "\" was held by a Hyper-V operation and expired before anyone confirmed it, so it did not run."
		}
		if err := s.raiseHeldAlert(ctx, tx, h.device, h.run, text); err != nil {
			return err
		}
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("jobs"), Action: "device.held_run_expired", Outcome: audit.Failure,
			OrganizationID: h.org, SiteID: h.site, DeviceID: h.device, TargetType: "job_run", TargetID: h.run.String(),
			Details: map[string]any{"reason": reason, "job": h.name}}); err != nil {
			return err
		}
	}
	return nil
}

func (s *Service) raiseHeldAlert(ctx context.Context, tx pgx.Tx, device, run uuid.UUID, text string) error {
	_, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
		VALUES (NULL, $1, 'A held run did not run', 'hyperv_held_run', NULL, 0, 'warning', $2, 'Held run', left($3, 500), 0, 0, now())
		ON CONFLICT (device_id, kind, subject) WHERE kind IN ('hyperv_operation_interrupted', 'hyperv_hold_expiring', 'hyperv_hold_long', 'hyperv_held_run') AND status <> 'resolved' DO NOTHING`,
		device, run.String(), text)
	return err
}

// hostRefused handles a run the host's own check refused (exit code 3): it ends failed with the plain reason, and its
// owner is told. It is never queued again by itself.
func (s *Service) hostRefused(ctx context.Context, tx pgx.Tx, device, run, job uuid.UUID, exit *int) error {
	if exit == nil || *exit != HeldExitCode {
		return nil
	}
	var held bool
	var name string
	var org, site uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT j.hv_held, j.script_name, r.organization_id, r.site_id FROM jobs j JOIN job_runs r ON r.job_id = j.id WHERE j.id = $1 AND r.id = $2`, job, run).
		Scan(&held, &name, &org, &site); err != nil || !held {
		return err
	}
	const why = "Held by a Hyper-V operation; not run."
	if _, err := tx.Exec(ctx, `UPDATE job_runs SET error = $2 WHERE id = $1 AND error = ''`, run, why); err != nil {
		return err
	}
	if err := s.raiseHeldAlert(ctx, tx, device, run, "\""+name+"\" was refused by the computer: a Hyper-V operation holds it. It was not run again."); err != nil {
		return err
	}
	return s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("jobs"), Action: "device.held_run_refused", Outcome: audit.Failure,
		OrganizationID: org, SiteID: site, DeviceID: device, TargetType: "job_run", TargetID: run.String(), Details: map[string]any{"job": name}})
}

// ---- the operation gate ----

// SetOperationGate gives the service the operation gate. Without it no operation action runs.
func (s *Service) SetOperationGate(g winmod.OperationGate) { s.operations = g }

// CredentialKeyFunc chooses, in the job's transaction, the key of the keystore credential an action that SealsCredential
// takes for one computer, from the validated parameters (without server-only ones). It returns an *apperr.Error to refuse.
// The key is added to the signed parameters as _credentialKey; the credential itself is never in the job.
type CredentialKeyFunc func(ctx context.Context, tx pgx.Tx, c access.Caller, device uuid.UUID, a winmod.Action, params map[string]any) (string, error)

// SetCredentialKey gives the service the credential-key chooser. Without it an action that SealsCredential does not run.
func (s *Service) SetCredentialKey(f CredentialKeyFunc) { s.credentialKey = f }

// needsGate says an action goes through the operation gate.
func needsGate(a winmod.Action) bool { return a.Operation != "" || a.Control != "" || a.Registered }

// mergeInjected adds the gate's server-only parameters to a request's parameters.
func mergeInjected(params json.RawMessage, inject map[string]any) (json.RawMessage, error) {
	if len(inject) == 0 {
		return params, nil
	}
	m := map[string]any{}
	if len(params) > 0 {
		if err := json.Unmarshal(params, &m); err != nil {
			return nil, err
		}
	}
	for k, v := range inject {
		m[k] = v
	}
	out, err := winmod.MarshalParams(m)
	if err != nil {
		return nil, err
	}
	if _, err := agentproto.CanonicalParams(out); err != nil {
		return nil, apperr.Conflict("params_too_large", "The request is too large to send with the server's lists. Nothing was started.")
	}
	return out, nil
}
