package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/lifecycle"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/replica"
)

// The unplanned failover (ADR-0115 section 6.2, W3-7b): the replica host (this device, B) raises its replica while the primary (A, the peer) is
// down. Hyper-V cannot tell a dead primary from a live one that is merely unreachable (the spike's S9): a replica of a dead primary shows
// Replicating, so the host's own table protects nothing by itself, and if A is in fact alive, Hyper-V pauses the VM there at its next replication
// cycle. The server therefore lets it start only on three gates and a typed acknowledgement, none of which makes up for another:
//
//  1. A's agent has not been in touch for PrimaryDownFor (checkUnplanned, and before the read in AuthorizeSwitchOverPeer);
//  2. the server's own read of A, dispatched just before the job (jobs, the inverse of the switch-over's ADR-0117 read), is never delivered;
//  3. B's fresh read shows the VM a replica in a whitelisted state (the host checks its table again, and that its replica's primary is A);
//
// and the person typed "SPLIT-BRAIN <vmName>". Completing it and rolling it back are separate actions on B (replica_failover_complete and
// replica_failover_rollback). Protecting it again needs A's old copy removed first, by a person (vm_remove_old_copy), and the split-brain
// watcher (split_brain.go) raises hyperv_replica_split_brain when A comes back and both copies run.

const (
	replicaUnplanned = "hyperv.replica_failover_unplanned"
	replicaComplete  = "hyperv.replica_failover_complete"
	replicaRollback  = "hyperv.replica_failover_rollback"

	kindReplicaUnplanned = replica.KindUnplanned

	// PrimaryDownFor is gate 1: how long the primary's agent must have been silent for an unplanned failover. It is twice the time after which a
	// host counts as offline (OnlineWithin), so a host that merely missed a few heartbeats is never taken for dead.
	PrimaryDownFor = 10 * time.Minute

	// CodePrimaryOnline: the primary is not known to be down (its agent was in touch recently, or it answered the server's read). A planned
	// failover, which loses nothing, is the way.
	CodePrimaryOnline = "primary_online"
	// CodeSplitBrainAck: the typed acknowledgement of the unplanned failover is missing.
	CodeSplitBrainAck = "split_brain_ack_required"
	// CodeOldCopyPresent: the old primary still holds its copy of a VM that was failed over while it was down; Hyper-V will not reverse the
	// replication onto it (S9), and a refused attempt already changes the replica's settings.
	CodeOldCopyPresent = "old_copy_present"
	// CodeNotFailedOver: the other host does not hold the VM failed over, so the copy here is not an old copy.
	CodeNotFailedOver = "not_failed_over"
)

// splitBrainAck is the typed acknowledgement an unplanned failover needs: the ADR-0117 break-glass phrase.
func splitBrainAck(vmName string) string { return "SPLIT-BRAIN " + vmName }

// requireSplitBrainAck refuses an unplanned failover without the typed acknowledgement.
func requireSplitBrainAck(req winmod.OperationRequest) (string, error) {
	want := splitBrainAck(str(req.Params, "vmName"))
	if !hasAck(req.Acks, want) {
		return "", apperr.Conflict(CodeSplitBrainAck, "Type "+strconv.Quote(want)+" to confirm that the primary is down and that you accept the risk of two running copies.")
	}
	return want, nil
}

// primaryLastSeen is when the primary's agent was last in touch; nil when never.
func primaryLastSeen(ctx context.Context, tx pgx.Tx, primary uuid.UUID) (*time.Time, error) {
	var seen *time.Time
	err := tx.QueryRow(ctx, `SELECT agent_last_seen_at FROM devices WHERE id = $1`, primary).Scan(&seen)
	return seen, err
}

// requirePrimaryDown is gate 1: the primary's agent has not been in touch for PrimaryDownFor.
func (s *Service) requirePrimaryDown(ctx context.Context, tx pgx.Tx, primary uuid.UUID, name string) (*time.Time, error) {
	seen, err := primaryLastSeen(ctx, tx, primary)
	if err != nil {
		return nil, err
	}
	if seen != nil && s.now().Sub(*seen) <= PrimaryDownFor {
		return seen, apperr.Conflict(CodePrimaryOnline, name+" has been in touch in the last ten minutes, so it is not known to be down. Use a planned failover, which loses nothing; if "+
			name+" is really down, wait until it has been silent for ten minutes. Nothing was started.")
	}
	return seen, nil
}

// authorizeUnplanned is what runs before the server dispatches its read of the primary (ADR-0117's prelude, inverted): the peer's identity
// and the caller's permission at its site, the typed acknowledgement and gate 1. Nothing is read from the primary for a request that would be
// refused anyway.
func (s *Service) authorizeUnplanned(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, primary uuid.UUID) error {
	p, err := s.checkReplicaPeerRecord(ctx, tx, req, primary)
	if err != nil {
		return err
	}
	if _, err := requireSplitBrainAck(req); err != nil {
		return err
	}
	_, err = s.requirePrimaryDown(ctx, tx, primary, p.name)
	return err
}

// checkUnplanned is the two-host part of the unplanned failover's preflight, after the host lock of both hosts and the generic preflight of B.
// Unlike every other two-host action it does not ask the peer to answer: the peer must be down.
func (s *Service) checkUnplanned(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, primary uuid.UUID, p replicaPeer, rd *peerData) error {
	dev := req.Device
	vm := strings.ToLower(str(req.Params, "vmId"))
	ack, err := requireSplitBrainAck(req)
	if err != nil {
		return err
	}
	seen, err := s.requirePrimaryDown(ctx, tx, primary, p.name)
	if err != nil {
		return err
	}
	// F2: the records of the relationship name the primary; the host checks again that its replica's primary server is the host named.
	realPeer, hasRecord, err := realReplicaPeer(ctx, tx, vm, dev.ID)
	if err != nil {
		return err
	}
	if hasRecord && realPeer != primary {
		return apperr.Conflict(CodeReplicaPeerMismatch, "The host named is not this virtual machine's primary: EasyRMM's records name another host. Name the host it replicates from.")
	}
	// An operation of the primary that never settled (it went down during it) is closed by a person first (Tasks: Close, for a host that is
	// offline), so that nobody fails over while its record says something may still be changing there.
	if err := s.checkPeerBusy(ctx, tx, req, primary, uuid.Nil); err != nil {
		return err
	}
	// Gate 3, the server's half: this host's fresh read shows the VM a replica in a state the table allows. A test replica stops a failover.
	local, err := readReplicaHost(ctx, tx, dev.ID)
	if err != nil {
		return err
	}
	if local.hasTest() {
		return apperr.Conflict(CodeReplicaTestOpen, "A test failover is still running on this host. Remove the test virtual machine first (Test the replica, then Remove the test).")
	}
	here := local.seen(vm)
	if !here.Known {
		return apperr.Conflict(CodeReplicaStateUnknown, "This host's replication has not been read in the last few minutes. Keep its Replication section open until it is read, and try again. Nothing was started.")
	}
	if here.Mode != "replica" || here.State != "replicating" {
		return apperr.Conflict("replica_state", "The replica is \""+here.Mode+"\", \""+here.State+"\". Only a replica that is replicating can be failed over while the primary is down.")
	}
	// The copy runs here after this: this host must be able to open its TPM (W3-6a). The primary is down, so this host's own read of its
	// replica decides; a VM with no key protector has nothing to open.
	if err := s.RequireTPMOpenable(ctx, tx, TPMCheck{Source: primary, Destination: dev.ID, VMID: vm, Code: CodeTPMDestinationCannotOpen}); err != nil {
		return err
	}
	rd.peers = []uuid.UUID{primary}
	rd.primaryName = p.name
	rd.audit["peer"] = p.name
	rd.audit["splitBrainAck"] = ack
	rd.audit["primaryLastSeen"] = nil
	if seen != nil {
		rd.audit["primaryLastSeen"] = seen.UTC().Format(time.RFC3339)
	}
	return nil
}

// checkOldCopyGone is the check of a plain reverse (protecting the VM again) on the host that took it over: after an unplanned failover from
// the peer, Hyper-V refuses to reverse onto the peer while its old copy is registered there (S9), and the refused attempt already changes this
// host's replica server. So the peer's fresh inventory must show the old copy gone.
func checkOldCopyGone(ctx context.Context, tx pgx.Tx, vm string, host, peer uuid.UUID, peerName string) error {
	var unplanned bool
	err := tx.QueryRow(ctx, `SELECT kind = $4 FROM hyperv_operations
		WHERE device_id = $2 AND $3 = ANY (peer_device_ids) AND lower(vm_id) = $1 AND kind IN ($4, 'replica_reverse')
		  AND state NOT IN ('not_started', 'rolled_back')
		ORDER BY created_at DESC, id LIMIT 1`, vm, host, peer, kindReplicaUnplanned).Scan(&unplanned)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && !unplanned) {
		return nil
	}
	if err != nil {
		return err
	}
	all, err := readInventory(ctx, tx, peer, SeenMaxAge)
	if err != nil {
		return err
	}
	inv := all.of(vm)
	switch {
	case !inv.Fresh || (!inv.Whole && !inv.Listed):
		return apperr.Conflict(CodeReplicaStateUnknown, peerName+" has not been read in the last few minutes, so the server cannot see that the old copy of this virtual machine is gone. Open "+
			peerName+"'s Hyper-V page, wait for it to be read, and try again. Nothing was changed.")
	case inv.Listed:
		return apperr.Conflict(CodeOldCopyPresent, peerName+" still holds the old copy of this virtual machine, and Hyper-V will not reverse the replication onto it while it is there. On "+
			peerName+", turn the old copy off and remove it (its disks are kept), then protect it again. Nothing was changed.")
	}
	return nil
}

// inventorySight is what a host's latest inventory says of one VM, if it was taken within the window.
type inventorySight struct {
	Fresh  bool
	Whole  bool
	Listed bool
	State  string
	Taken  time.Time
}

// readInventory reads a host's latest inventory of every VM, fresh when taken within maxAge (by the transaction's clock).
func readInventory(ctx context.Context, tx pgx.Tx, host uuid.UUID, maxAge time.Duration) (inventoryVMs, error) {
	var taken time.Time
	var age float64
	var data []byte
	err := tx.QueryRow(ctx, `SELECT taken_at, extract(epoch FROM now() - taken_at)::float8, data FROM windows_module_snapshots
		WHERE device_id = $1 AND action = $2 AND params_hash = ''`, host, InventoryAction).Scan(&taken, &age, &data)
	if errors.Is(err, pgx.ErrNoRows) {
		return inventoryVMs{}, nil
	}
	if err != nil {
		return inventoryVMs{}, err
	}
	return parseInventory(data, taken, dur(age) <= maxAge), nil
}

// parseInventory reads the inventory's result; one that cannot be parsed proves nothing and reads as no inventory.
func parseInventory(data []byte, taken time.Time, fresh bool) inventoryVMs {
	var inv struct {
		Truncated bool `json:"truncated"`
		VMs       []struct {
			ID    string `json:"id"`
			State string `json:"state"`
		} `json:"vms"`
	}
	if json.Unmarshal(data, &inv) != nil {
		return inventoryVMs{}
	}
	out := inventoryVMs{Fresh: fresh, Whole: !inv.Truncated, Taken: taken, states: map[string]string{}}
	for _, v := range inv.VMs {
		out.states[strings.ToLower(strings.Trim(v.ID, "{}"))] = strings.ToLower(v.State)
	}
	return out
}

// inventoryVMs is a host's latest inventory: the state of each VM it lists, by ID.
type inventoryVMs struct {
	Fresh  bool
	Whole  bool
	Taken  time.Time
	states map[string]string
}

// of says what the inventory shows of one VM.
func (i inventoryVMs) of(vm string) inventorySight {
	st, ok := i.states[strings.ToLower(strings.Trim(vm, "{}"))]
	return inventorySight{Fresh: i.Fresh, Whole: i.Whole, Listed: ok, State: st, Taken: i.Taken}
}

// checkOldCopy is the gate of vm_remove_old_copy on the old primary (this device): the other host's fresh read must show it holds the VM
// failed over (or is its primary now). That is positive evidence that the copy here is the old one; without it nothing is removed.
func (s *Service) checkOldCopy(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	dev := req.Device
	peer, err := uuid.Parse(str(req.Params, "peerDeviceId"))
	if err != nil || peer == dev.ID {
		return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "Name the host that holds the virtual machine now.")
	}
	if err := lockHostPair(ctx, tx, dev.ID, peer); err != nil {
		return winmod.OperationCheck{}, err
	}
	p, err := s.checkReplicaPeerRecord(ctx, tx, req, peer)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	if err := s.checkChange(ctx, tx, dev.ID, req); err != nil {
		return winmod.OperationCheck{}, err
	}
	vm := strings.ToLower(str(req.Params, "vmId"))
	other, err := readReplicaHost(ctx, tx, peer)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	seen := other.seen(vm)
	switch {
	case !seen.Known:
		return winmod.OperationCheck{}, apperr.Conflict(CodeReplicaStateUnknown, p.name+"'s replication has not been read in the last few minutes, so the server cannot see that it holds this virtual machine. Open "+
			p.name+"'s Replication section, wait for it to be read, and try again. Nothing was removed.")
	case seen.Mode == "primary" || (seen.Mode == "replica" && strings.HasPrefix(seen.State, "failed_over")):
	default:
		return winmod.OperationCheck{}, apperr.Conflict(CodeNotFailedOver, p.name+" does not hold this virtual machine failed over (its replication is \""+seen.Mode+"\", \""+seen.State+
			"\"), so the copy here is not an old copy. Nothing was removed.")
	}
	return winmod.OperationCheck{Data: &oldCopyData{peer: peer, peerSite: p.site, peerName: p.name, mode: seen.Mode, state: seen.State}}, nil
}

// oldCopyData is what the gate keeps of an old copy's removal for its audit rows.
type oldCopyData struct {
	peer, peerSite        uuid.UUID
	peerName, mode, state string
}

// recordOldCopy audits the removal of an old copy on both hosts: the framework's own row is the old primary's alone.
func (s *Service) recordOldCopy(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, chk winmod.OperationCheck, job uuid.UUID) error {
	d, ok := chk.Data.(*oldCopyData)
	if !ok {
		return errors.New("hyperv: an old copy's removal without its check")
	}
	details := map[string]any{"jobId": job.String(), "vm": str(req.Params, "vmName"), "vmId": str(req.Params, "vmId"), "oldPrimary": req.Device.Name,
		"holder": d.peerName, "holderReplication": d.mode + "/" + d.state, "disksKept": true}
	for _, h := range []struct{ device, site uuid.UUID }{{req.Device.ID, req.Device.Site}, {d.peer, d.peerSite}} {
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: req.Caller.Actor, Action: "hyperv.old_copy_remove_requested", Outcome: audit.Success, OrganizationID: req.Device.Org,
			SiteID: h.site, DeviceID: h.device, TargetType: "hyperv_vm", TargetID: strings.ToLower(str(req.Params, "vmId")), Details: details}); err != nil {
			return err
		}
	}
	return nil
}

// recordFailoverEnd audits completing or rolling back a failover on both hosts (ADR-0115: every two-host action does):
// the framework's own row is that of the host that runs it. The other host is the one of this virtual machine's newest
// replica relationship with it; with none on record, the row is this host's alone.
func (s *Service) recordFailoverEnd(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, job uuid.UUID) error {
	vm, dev := strings.ToLower(str(req.Params, "vmId")), req.Device
	var peer, peerSite uuid.UUID
	var peerName string
	err := tx.QueryRow(ctx, `SELECT d.id, d.site_id, d.name FROM (
			SELECT CASE WHEN o.device_id = $2 THEN o.peer_device_ids[1] ELSE o.device_id END AS peer, o.created_at, o.id FROM hyperv_operations o
			WHERE o.kind IN ($3, 'replica_enable', 'replica_failover_planned', 'replica_reverse') AND lower(o.vm_id) = $1
			  AND (o.device_id = $2 OR $2 = ANY (o.peer_device_ids))) x
		JOIN devices d ON d.id = x.peer AND d.organization_id = $4
		ORDER BY x.created_at DESC, x.id LIMIT 1`, vm, dev.ID, kindReplicaUnplanned, dev.Org).Scan(&peer, &peerSite, &peerName)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	details := map[string]any{"jobId": job.String(), "vm": str(req.Params, "vmName"), "vmId": vm, "host": dev.Name}
	hosts := []struct{ device, site uuid.UUID }{{dev.ID, dev.Site}}
	if err == nil {
		details["peer"] = peerName
		hosts = append(hosts, struct{ device, site uuid.UUID }{peer, peerSite})
	}
	for _, h := range hosts {
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: req.Caller.Actor, Action: req.Action.Name + "_requested", Outcome: audit.Success, OrganizationID: dev.Org,
			SiteID: h.site, DeviceID: h.device, TargetType: "hyperv_vm", TargetID: vm, Details: details}); err != nil {
			return err
		}
	}
	return nil
}

// isOldCopyRemoval says the request removes an old copy.
func isOldCopyRemoval(name string) bool { return name == lifecycle.OldCopyAction }
