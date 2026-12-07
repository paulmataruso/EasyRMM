package linuxfw

import (
	"context"
	_ "embed" // the policy part of the script
	"encoding/json"
	"errors"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
	"github.com/paulmataruso/easyrmm/server/internal/fwpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The Linux half of the firewall policy wizard (ADR-0101, plan section 3.6): the module that builds the wizard's
// jobs for fwpolicy.Service and settles their results. The host script is policy.sh, which sits inside linuxfw.sh.
// The policy actions are not in `actions`: they are reached only through fwpolicy (preview first) and the
// device's changes (keep, revert), never through Start.

//go:embed policy.sh
var policyScript string

// policyMarker is where the policy text goes in linuxfw.sh.
const policyMarker = "# @@POLICY@@\n"

// The modules of the policy's changes (device_changes.module). The undo is a change of its own: a person keeps it,
// and keeping it marks the policy it took away as undone.
const (
	ModulePolicy     = fwpolicy.Module
	ModulePolicyUndo = "firewall_policy_undo"
)

// The actions of a policy job.
const (
	ActionPolicyPorts   = "policy_ports"
	ActionPolicyPreview = "policy_preview"
	ActionPolicyApply   = "policy_apply"
	ActionPolicyUndo    = "policy_undo"
	ActionPolicyKeep    = "policy_keep"
	ActionPolicyRevert  = "policy_revert"
	ActionPolicyStatus  = "policy_status"
)

var policyActions = []string{ActionPolicyPorts, ActionPolicyPreview, ActionPolicyApply, ActionPolicyUndo, ActionPolicyKeep, ActionPolicyRevert, ActionPolicyStatus}

func isPolicyAction(a string) bool { return slices.Contains(policyActions, a) }

// fullScript is the firewall script with the policy part in it.
func fullScript() string { return strings.Replace(script, policyMarker, policyScript+"\n", 1) }

// RegisterPolicy joins the policy wizard: the writes are gated, the two modules are kept and reverted through the
// device's changes, and this module serves Linux computers for the wizard. Call it while the server starts, after
// RegisterChanges.
func (s *Service) RegisterPolicy(c *changes.Service, p *fwpolicy.Service) {
	s.changes, s.policy = c, p
	c.RegisterWrites(jobs.KindLinuxFirewall, ActionPolicyApply, ActionPolicyUndo)
	for _, name := range []string{ModulePolicy, ModulePolicyUndo} {
		c.RegisterModule(changes.Module{
			Name: name, Perm: rbac.PermDeviceHarden,
			Keep: func(ch changes.Change) jobs.NativeJob {
				return s.policyChangeJob(ch, ActionPolicyKeep, "Firewall policy: keep the change")
			},
			Revert: func(ch changes.Change) jobs.NativeJob {
				return s.policyChangeJob(ch, ActionPolicyRevert, "Firewall policy: put the change back")
			},
			Status: func(ch changes.Change) jobs.NativeJob {
				return s.policyChangeJob(ch, ActionPolicyStatus, "Firewall policy: read the change")
			},
		})
	}
	p.RegisterBackend(fwcatalog.Linux, policyBackend{s})
}

// policyPayload is what a policy job keeps for its result's reader.
type policyPayload struct {
	Action  string          `json:"action"`
	OpID    uuid.UUID       `json:"opId"`
	SpecSha string          `json:"specSha,omitempty"`
	Spec    json.RawMessage `json:"spec,omitempty"`
	// Undoes is the policy change an undo takes away (set on the undo's own jobs).
	Undoes uuid.UUID `json:"undoes,omitempty"`
}

// policyChangeJob keeps, reverts or reads one policy change on its computer.
func (s *Service) policyChangeJob(ch changes.Change, action, label string) jobs.NativeJob {
	pl := policyPayload{Action: action, OpID: ch.ID}
	var spec struct {
		Undoes uuid.UUID `json:"undoes"`
	}
	if json.Unmarshal(ch.Spec, &spec) == nil {
		pl.Undoes = spec.Undoes
	}
	return s.policyJob(action, label, pl, []string{"p-op=" + ch.ID.String()}, readTimeout, rbac.PermDeviceHarden, "change the firewall")
}

func (s *Service) policyJob(action, label string, pl policyPayload, words []string, timeout int, perm rbac.Permission, verb string) jobs.NativeJob {
	args := append([]string{action}, words...)
	for _, e := range s.serverArgs() {
		args = append(args, "srv="+e)
	}
	args = append(args, "time-limit="+strconv.Itoa(timeout))
	payload, _ := json.Marshal(pl)
	details := map[string]any{"action": action}
	if pl.OpID != uuid.Nil {
		details["opId"] = pl.OpID.String()
	}
	return jobs.NativeJob{
		Kind: jobs.KindLinuxFirewall, Name: label, Shell: agentproto.ShellBash, Body: scriptWithRevert(), Args: args,
		Timeout: timeout, Payload: payload, Perm: perm, Verb: verb, Platform: "linux",
		AuditAction: "device.linux_firewall", Details: details,
	}
}

// policyBackend is the Linux module as fwpolicy sees it.
type policyBackend struct{ s *Service }

func (policyBackend) ReadPerm() rbac.Permission { return rbac.PermScriptRun }

// Ports reads the SSH ports the computer last reported. With none known it asks the computer and answers
// ports_unknown: the wizard never takes 22 for granted.
func (b policyBackend) Ports(ctx context.Context, c access.Caller, d *devices.Device) (fwpolicy.HostPorts, error) {
	var raw []byte
	err := b.s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT ssh_ports FROM linux_firewall_snapshots WHERE device_id = $1`, d.ID).Scan(&raw)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return fwpolicy.HostPorts{}, err
	}
	var ports []string
	_ = json.Unmarshal(raw, &ports)
	if len(ports) > 0 {
		return fwpolicy.HostPorts{SSH: ports}, nil
	}
	if _, err := b.s.jobs.CreateNativeJob(ctx, c, d.ID, b.s.policyJob(ActionPolicyPorts, "Firewall policy: read the SSH ports",
		policyPayload{Action: ActionPolicyPorts}, nil, readTimeout, rbac.PermScriptRun, "check the firewall")); err != nil {
		return fwpolicy.HostPorts{}, err
	}
	return fwpolicy.HostPorts{}, apperr.Conflict("ports_unknown", "This computer's SSH ports are being read. Try again in a few seconds.")
}

// specWords are the script's words for a specification.
func specWords(r fwpolicy.Request) []string {
	sp := r.Spec
	w := []string{"p-op=" + sp.OpID.String(), "p-window=" + strconv.Itoa(sp.RevertMinutes*60), "p-echo=" + sp.ICMPEcho}
	if sp.VirtualNetworks {
		w = append(w, "p-vnet=1")
	} else {
		w = append(w, "p-vnet=0")
	}
	for _, p := range r.Ports.SSH {
		w = append(w, "p-sshport="+p)
	}
	for _, m := range sp.Management {
		w = append(w, "p-mgmt="+m)
	}
	allow := func(proto, port, from string, addrs []string) {
		w = append(w, "p-allow="+proto+"|"+port+"|"+from+"|"+strings.Join(addrs, ","))
	}
	for _, rs := range r.Resolved {
		for _, rule := range rs.Rules {
			if rule.Protocol == fwcatalog.TCP || rule.Protocol == fwcatalog.UDP {
				allow(rule.Protocol, rule.Port, rs.From, rs.Addresses)
			}
		}
	}
	for _, e := range sp.ExtraPorts {
		allow(e.Protocol, e.Port, e.From, e.Addresses)
	}
	for _, k := range sp.Keep {
		if k.Disable {
			w = append(w, "p-drop="+k.Ref)
		}
	}
	for _, a := range sp.Acknowledged {
		w = append(w, "p-ack="+a)
	}
	return w
}

func (b policyBackend) PreviewJob(ctx context.Context, c access.Caller, r fwpolicy.Request) (*jobs.Job, error) {
	spec, _ := json.Marshal(r.Spec)
	pl := policyPayload{Action: ActionPolicyPreview, OpID: r.Spec.OpID, SpecSha: r.SpecSha, Spec: spec}
	return b.s.jobs.CreateNativeJob(ctx, c, r.Device.ID, b.s.policyJob(ActionPolicyPreview, "Firewall policy: preview", pl, specWords(r),
		readTimeout, rbac.PermScriptRun, "check the firewall"))
}

// settledAfter is how long a closed change waits before the host is told it may drop its record (changes.SettledAfter).
const settledAfter = changes.SettledAfter

// cleanWords names the computer's settled changes, so that the host drops its records of them with the next change.
// Only a change the server has closed as kept, reverted, undone or refused is named, and never a failed revert.
func cleanWords(list []changes.Change, now time.Time) []string {
	var w []string
	for _, ch := range list {
		switch ch.Status {
		case changes.StatusKept, changes.StatusReverted, changes.StatusUndone, changes.StatusRefused:
		default:
			continue
		}
		if ch.Open || ch.ClosedAt == nil || now.Sub(*ch.ClosedAt) < settledAfter {
			continue
		}
		w = append(w, "p-clean="+ch.ID.String())
	}
	return w
}

// settledWords reads the computer's changes for cleanWords; a failed read names none (the host's own seven days remain).
func (s *Service) settledWords(ctx context.Context, c access.Caller, device uuid.UUID) []string {
	if s.changes == nil {
		return nil
	}
	list, err := s.changes.List(ctx, c, device)
	if err != nil {
		return nil
	}
	return cleanWords(list, time.Now())
}

func (b policyBackend) ApplyJob(ctx context.Context, c access.Caller, r fwpolicy.Request) (*jobs.Job, error) {
	pl := policyPayload{Action: ActionPolicyApply, OpID: r.Spec.OpID, SpecSha: r.SpecSha}
	nj := b.s.policyJob(ActionPolicyApply, "Firewall policy: apply", pl, append(specWords(r), b.s.settledWords(ctx, c, r.Device.ID)...), changeTimeout, rbac.PermDeviceHarden, "change the firewall")
	nj.Action, nj.Change = ActionPolicyApply, r.Change
	return b.s.jobs.CreateNativeJob(ctx, c, r.Device.ID, nj)
}

func (b policyBackend) UndoJob(ctx context.Context, c access.Caller, d *devices.Device, kept changes.Change) (*jobs.Job, error) {
	op := uuid.New()
	spec, _ := json.Marshal(struct {
		Undoes uuid.UUID `json:"undoes"`
	}{kept.ID})
	pl := policyPayload{Action: ActionPolicyUndo, OpID: op, Undoes: kept.ID}
	words := append([]string{"p-op=" + op.String(), "p-window=" + strconv.Itoa(changes.DefaultWindow)}, b.s.settledWords(ctx, c, d.ID)...)
	nj := b.s.policyJob(ActionPolicyUndo, "Firewall policy: take away", pl, words, changeTimeout, rbac.PermDeviceHarden, "change the firewall")
	nj.Action = ActionPolicyUndo
	nj.Change = &jobs.ChangeRef{OpID: op, Module: ModulePolicyUndo, WindowSeconds: changes.DefaultWindow, Spec: spec}
	return b.s.jobs.CreateNativeJob(ctx, c, d.ID, nj)
}

// recordPolicy reads the result of a policy job, in the result's transaction.
func (s *Service) recordPolicy(ctx context.Context, tx pgx.Tx, r jobs.NativeResult, res *Result, p jobPayload) error {
	switch p.Action {
	case ActionPolicyPorts:
		if !res.OK {
			return jobs.RefusedResult(res.Error)
		}
		return s.storeSSHPorts(ctx, tx, r.Device, res.Policy)
	case ActionPolicyPreview:
		if !res.OK {
			return jobs.RefusedResult(res.Error)
		}
		if s.policy == nil || p.OpID == uuid.Nil {
			return jobs.RefusedResult("the preview is not for a known operation")
		}
		if err := s.policy.RecordPreview(ctx, tx, r.Device, p.OpID, p.SpecSha, p.Spec, res.Policy); err != nil {
			return err
		}
		// The preview also read the ports sshd uses now: keep them, so that a stale list heals with the next preview.
		_ = s.storeSSHPorts(ctx, tx, r.Device, res.Policy)
		return nil
	case ActionPolicyApply, ActionPolicyUndo:
		if !res.OK {
			// The computer turned the change down before it changed anything: close the change with the reason.
			return s.settle(ctx, tx, p.OpID, changes.HostRefused, "", map[string]string{"code": res.Code, "message": res.Error})
		}
	default:
		if !res.OK {
			return jobs.RefusedResult(res.Error)
		}
	}
	if res.Change == nil {
		return jobs.RefusedResult("did not report the change it was for")
	}
	if err := s.settle(ctx, tx, p.OpID, res.Change.State, res.Change.Deadline, res.Change); err != nil {
		return err
	}
	if res.Change.State == changes.HostKept && p.Undoes != uuid.Nil && s.changes != nil {
		// The undo was kept: the policy it took away is undone.
		return s.changes.MarkUndone(ctx, tx, p.Undoes)
	}
	return nil
}

// storeSSHPorts keeps the SSH ports a computer reported.
func (s *Service) storeSSHPorts(ctx context.Context, tx pgx.Tx, device uuid.UUID, raw json.RawMessage) error {
	var v struct {
		SSHPorts []string `json:"sshPorts"`
	}
	if err := json.Unmarshal(raw, &v); err != nil || len(v.SSHPorts) == 0 {
		return jobs.RefusedResult("did not report its SSH ports")
	}
	for _, p := range v.SSHPorts {
		if n, err := strconv.Atoi(p); err != nil || n < 1 || n > 65535 {
			return jobs.RefusedResult("reported an SSH port that is not valid")
		}
	}
	ports, _ := json.Marshal(v.SSHPorts)
	_, err := tx.Exec(ctx, `INSERT INTO linux_firewall_snapshots (device_id, ssh_ports) VALUES ($1, $2)
		ON CONFLICT (device_id) DO UPDATE SET ssh_ports = EXCLUDED.ssh_ports`, device, ports)
	return err
}
