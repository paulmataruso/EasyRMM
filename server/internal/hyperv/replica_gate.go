package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/replica"
)

// The server's half of Hyper-V Replica (wave 2, WP-R). replica_unconfigure_host takes the generic preflight of an operation. So do
// replica_configure_host and replica_enable, which replicate
// over Kerberos and HTTP and so need the organization's opt-in (CheckUnencryptedReplica, in the job's transaction, before a job exists),
// and replica_failover_planned and replica_reverse, the two halves of a planned failover. All but the host actions touch two hosts: the other one
// is recorded as the operation's peer, so both hosts are held, locked and audited (the schema has peer_device_ids for it; nothing wrote it
// until now).
//
// The (state, action) table is not here: the VM's replication state is read on the computer under its journal's mutex (winmod/hyperv/replica),
// never from a snapshot. What the server can see, and the host cannot, is the other host. The failover decisions are made from the VM's REAL
// replication state on the hosts (the host-wide replica_status the server last read, which must be fresh), never from the terminal state of a
// record alone: a record that was lost, failed, closed or abandoned must not strand a virtual machine with no way back.
//
//   - Cancel (Stop-VMFailover on the primary) is a local act on the primary: the host's own table allows it only while the primary really is
//     prepared for failover, so the server does not ask for a succeeded preparation, and it does not need the replica host to be online. It only
//     refuses when the replica host really has switched over (its read shows it failed over or primary), when a switch-over of it is open, or,
//     with no fresh read of it, when the records cannot show that the switch-over never began.
//   - Switching over requires a succeeded preparation that is not stale, and the primary's REAL state: fresh, prepared for failover, and off.
//     So a preparation that was canceled outside EasyRMM can never raise an old copy on the replica host while the primary runs.

const (
	replicaConfigure = "hyperv.replica_configure_host"
	replicaStop      = "hyperv.replica_unconfigure_host"
	replicaEnable    = "hyperv.replica_enable"
	replicaPlanned   = "hyperv.replica_failover_planned"
	replicaReverse   = "hyperv.replica_reverse"
	replicaRemove    = "hyperv.replica_remove"
	replicaTest      = "hyperv.replica_failover_test"
	replicaSuspend   = "hyperv.replica_suspend"
	replicaResume    = "hyperv.replica_resume"
	replicaResync    = "hyperv.replica_resync"

	// The kinds of the records (winmod/hyperv/replica).
	kindReplicaPlanned = "replica_failover_planned"
	kindReplicaReverse = "replica_reverse"
	modePrepare        = "prepare"
	modeCancel         = "cancel"
	codePeerOffline    = "peer_offline"

	// CodeFailoverNotPrepared and CodeFailoverSwitched are the conflict codes of the order of a planned failover.
	CodeFailoverNotPrepared = "failover_not_prepared"
	CodeFailoverSwitched    = "failover_already_switched"
	// CodeFailoverStale: the preparation is too old to switch over on the strength of it. CodeReplicaStateUnknown: the other host's real state
	// is needed and the server has no fresh read of it. CodeReplicaInFlight: a planned failover of the VM is in progress. CodeReplicaTestOpen: a
	// test replica exists on the replica host.
	CodeFailoverStale       = "failover_prepare_stale"
	CodeReplicaStateUnknown = "replica_state_unknown"
	CodeReplicaInFlight     = "replica_failover_in_progress"
	CodeReplicaTestOpen     = "replica_test_open"
	CodeReplicaServer       = "replica_server_unverified"
	// CodeReplicaPeerMismatch: the host named as the replica peer is not this virtual machine's real replica host (F2).
	CodeReplicaPeerMismatch = "replica_peer_mismatch"

	// SeenMaxAge is how old the server's read of a host's replication (the host-wide replica_status) may be for a failover decision to rest on
	// it. A tab that is open reads it at least every two minutes; every replica operation drops it, so it is read again after one.
	SeenMaxAge = 5 * time.Minute
	// SwitchSeenMaxAge is the much tighter window the switch-over uses for its read of the primary: the primary's replication must have been read
	// within the last minute, right before the failover, so that a preparation canceled outside EasyRMM moments ago cannot be switched over on a
	// stale read (F1). It is measured on the real clock (clock_timestamp), not the transaction's start, so a long wait for the host lock cannot
	// make a stale read look fresh.
	SwitchSeenMaxAge = time.Minute
	// PreparedMaxAge is how long a succeeded preparation lets the replica host switch over. After it the primary is canceled (or prepared
	// again): a primary left off and prepared for longer is a mistake that should be looked at, not carried on.
	PreparedMaxAge = time.Hour
)

// isReplicaOperation says a request is one of the replica operations.
func isReplicaOperation(name string) bool {
	switch name {
	case replicaConfigure, replicaStop, replicaEnable, replicaPlanned, replicaReverse, replicaUnplanned:
		return true
	}
	return false
}

// replicaNeedsOptIn: the actions that set up replication over Kerberos and HTTP.
func replicaNeedsOptIn(name string) bool { return name == replicaConfigure || name == replicaEnable }

// replicaGuarded: the plain actions that reach the gate only to be refused when they would break a planned failover in flight (the other
// host's half of it is a record of another device, which a script cannot see).
func replicaGuarded(name string) bool {
	switch name {
	case replicaRemove, replicaTest, replicaSuspend, replicaResume, replicaResync, replicaComplete, replicaRollback:
		return true
	}
	return false
}

// replicaTwoHost: the actions that name another Hyper-V host.
func replicaTwoHost(name string) bool {
	return name == replicaEnable || name == replicaPlanned || name == replicaReverse || name == replicaUnplanned
}

// peerData is what a two-host request (a replica request, or a half of a pair) adds to its record: the peer host, what the console showed
// or the pair binds (detail) and what the audit rows say.
type peerData struct {
	peers  []uuid.UUID
	detail map[string]any
	audit  map[string]any
	// primaryName is the primary an unplanned failover names to its host (replica.ParamPrimaryServer).
	primaryName string
}

// apply writes the peer and the detail of the record, in the job's transaction, before the audit row of the record is written, so that the
// row is written for both hosts.
func (r *peerData) apply(ctx context.Context, tx pgx.Tx, id uuid.UUID) error {
	peers := r.peers
	if peers == nil {
		peers = []uuid.UUID{}
	}
	_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET peer_device_ids = $2, detail = detail || $3::jsonb WHERE id = $1`, id, peers, raw(r.detail))
	return err
}

// checkReplica is the preflight of a replica operation: the organization's opt-in, the other host, the order of a planned failover, and then
// the generic preflight of an operation (host lock, revert_pending, idempotent opId, restart, one open operation per VM, hold).
func (s *Service) checkReplica(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	a, dev := req.Action, req.Device
	rd := &peerData{detail: map[string]any{}, audit: map[string]any{}}
	// The one place the setting is read: in this transaction, before any job exists. With it on, the audit row carries the warning.
	if replicaNeedsOptIn(a.Name) {
		if err := CheckUnencryptedReplica(ctx, tx, dev.Org); err != nil {
			return winmod.OperationCheck{}, err
		}
		rd.audit["warning"] = UnencryptedReplicaWarning
	}
	var peer uuid.UUID
	if replicaTwoHost(a.Name) {
		var err error
		if peer, err = uuid.Parse(str(req.Params, "peerDeviceId")); err != nil {
			return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "Name the other Hyper-V host.")
		}
		if peer == dev.ID {
			return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "The other host must be another computer.")
		}
		// Both hosts are locked, in one order, so that two requests that name the same two hosts cannot wait for each other.
		if err := lockHostPair(ctx, tx, dev.ID, peer); err != nil {
			return winmod.OperationCheck{}, err
		}
	}
	chk, err := s.checkStart(ctx, tx, req)
	if err != nil {
		return chk, err
	}
	if replicaTwoHost(a.Name) {
		if err := s.checkReplicaTwoHosts(ctx, tx, req, peer, rd); err != nil {
			return chk, err
		}
	}
	rd.detail = replicaDetail(req)
	if d, ok := chk.Data.(*opData); ok {
		d.peer = rd
	}
	if a.Name == replicaUnplanned {
		chk.Inject[replica.ParamPrimaryServer] = rd.primaryName
	}
	return chk, nil
}

// AuthorizeSwitchOverPeer authorizes the caller to run a two-host replica action against the named peer, before the server takes any
// side-effecting action for it. The F1 switch-over (ADR-0117) dispatches the server's own read of the primary (the peer) before the job's
// transaction opens; this runs first, in a read-only transaction, so that read is never dispatched for an unauthorized request. It is exactly the
// peer-identity authorization of the two-host preflight (the peer is in the device's organization and the caller holds the action's permission at
// the peer's site) and nothing else: no host locks, no replication state, no records. For any non-two-host action it is a no-op.
func (s *Service) AuthorizeSwitchOverPeer(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) error {
	if !replicaTwoHost(req.Action.Name) {
		return nil
	}
	peer, err := uuid.Parse(str(req.Params, "peerDeviceId"))
	if err != nil {
		return apperr.Invalid("params.peerDeviceId", "Name the other Hyper-V host.")
	}
	if peer == req.Device.ID {
		return apperr.Invalid("params.peerDeviceId", "The other host must be another computer.")
	}
	if req.Action.Name == replicaUnplanned {
		return s.authorizeUnplanned(ctx, tx, req, peer)
	}
	_, err = s.checkReplicaPeerRecord(ctx, tx, req, peer)
	return err
}

// replicaTPMCheck is the destination check a replica request needs: replica_enable sends the VM's copy to the peer, the planned failover's
// preparation on the primary is the start of its move there, and the switch-over on the replica host starts the copy here.
func replicaTPMCheck(action string, cancel bool, params map[string]any, device, peer uuid.UUID, vm string) (TPMCheck, bool) {
	switch {
	case action == replicaEnable:
		return TPMCheck{Source: device, Destination: peer, VMID: vm, Code: CodeReplicaTPMUnprotected}, true
	case action == replicaPlanned && !cancel:
		return TPMCheck{Source: device, Destination: peer, VMID: vm, Code: CodeTPMDestinationCannotOpen}, true
	case action == replicaReverse && boolParam(params, "switchOver"):
		return TPMCheck{Source: peer, Destination: device, VMID: vm, Code: CodeTPMDestinationCannotOpen}, true
	}
	return TPMCheck{}, false
}

// checkReplicaTwoHosts is the part of the preflight that concerns the other host. A cancel of a preparation is a local act on the primary
// (Stop-VMFailover), so it does not need the replica host to be online or to answer: it is refused only for what the replica host's real state,
// or the records when that cannot be read, say about a switch-over.
func (s *Service) checkReplicaTwoHosts(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID, rd *peerData) error {
	a, dev := req.Action, req.Device
	cancel := a.Name == replicaPlanned && str(req.Params, "mode") == modeCancel
	vm := strings.ToLower(str(req.Params, "vmId"))
	p, err := s.checkReplicaPeerRecord(ctx, tx, req, peer)
	if err != nil {
		return err
	}
	if a.Name == replicaUnplanned {
		return s.checkUnplanned(ctx, tx, req, peer, p, rd)
	}
	peerHost, err := readReplicaHost(ctx, tx, peer)
	if err != nil {
		return err
	}
	if !cancel {
		if err := s.checkReplicaPeerLive(ctx, tx, req, peer); err != nil {
			return err
		}
	}
	if err := s.checkPeerBusy(ctx, tx, req, peer, uuid.Nil); err != nil {
		return err
	}
	if server := str(req.Params, "replicaServer"); server != "" {
		if err := checkReplicaServer(server, p.name, peerHost.FQDN); err != nil {
			return err
		}
	}
	rd.peers = []uuid.UUID{peer}
	rd.audit["peer"] = p.name
	// Protecting the VM again after an unplanned failover: the old primary's copy must be gone first (S9).
	if a.Name == replicaReverse && !boolParam(req.Params, "switchOver") {
		if err := checkOldCopyGone(ctx, tx, vm, dev.ID, peer, p.name); err != nil {
			return err
		}
	}
	// The VM's copy runs on the other host after this (a replica, or the failover): that host must be able to open its TPM (ADR-0115
	// sections 6.4 and 8.3). A cancel moves nothing.
	if tc, ok := replicaTPMCheck(a.Name, cancel, req.Params, dev.ID, peer, vm); ok {
		if err := s.RequireTPMOpenable(ctx, tx, tc); err != nil {
			return err
		}
	}
	var kind string
	switch {
	case cancel:
		kind = modeCancel
	case a.Name == replicaReverse && boolParam(req.Params, "switchOver"):
		kind = "switch"
	default:
		return nil
	}
	recs, err := recentReplicaRecords(ctx, tx, vm, dev.ID, peer)
	if err != nil {
		return err
	}
	seen := peerHost.seen(vm)
	switch kind {
	case "switch":
		// The replica host is this one: a test replica on it stops the failover, and Hyper-V would only refuse it halfway.
		local, err := readReplicaHost(ctx, tx, dev.ID)
		if err != nil {
			return err
		}
		if local.hasTest() {
			return apperr.Conflict(CodeReplicaTestOpen, "A test failover is still running on this host. Remove the test virtual machine first (Test the replica, then Remove the test), and fail over after that.")
		}
		opAge, err := newestOpAge(ctx, tx, dev.ID, peer)
		if err != nil {
			return err
		}
		return failoverOrder(kind, recs, peer, seen, peerHost.AgeTx, peerHost.AgeReal, opAge, false)
	case modeCancel:
		// F2: the host named must be this virtual machine's real replica host. The records of the relationship name it; without a record, a
		// fresh read of the named host must show it holds the replica (a replica carries the primary's VM ID), or the server will not cancel.
		realPeer, hasRecord, err := realReplicaPeer(ctx, tx, vm, dev.ID)
		if err != nil {
			return err
		}
		// F6 break-glass (ADR-0117): the operator may force a cancel to recover a prepared primary when the partner host is down, by sending the
		// typed risk acknowledgement "SPLIT-BRAIN <vmName>" in the request's acks (distinct from the base typed confirmation, so one paste cannot
		// satisfy both; the action's step-up still applies). force overrides only the can't-confirm refusals below; it never overrides the F2
		// peer-identity check or positive evidence that the partner switched over.
		force := false
		if wantAck := "SPLIT-BRAIN " + str(req.Params, "vmName"); hasAck(req.Acks, wantAck) {
			force = true
			rd.audit["forced"] = true
			rd.audit["forceAck"] = wantAck
			rd.audit["primaryUnconfirmed"] = !seen.Known
		}
		if err := cancelPeerVerdict(realPeer, hasRecord, peer, seen, force); err != nil {
			return err
		}
		// F3: a read of the replica host that is not newer than the newest replica record of either host has been overtaken by that record, so
		// the records decide (the worse of real state and records); a stale "replica" read cannot authorize a cancel after the host switched over.
		seen = staleAgainstRecords(seen, peerHost.AgeTx, recs)
		return failoverOrder(kind, recs, peer, seen, 0, 0, 0, force)
	}
	return nil
}

// cancelPeerVerdict judges whether the host named as the replica peer may be trusted for a cancel (F2): when a record of the relationship names
// the real peer, it must be the one named; with no record, the named host's own fresh read must show it holds this virtual machine's replica.
// force is the break-glass acknowledgement (F6, ADR-0117): it overrides ONLY the can't-confirm refusal (no record and no fresh read of the named
// host), to recover a prepared primary when the partner host is down. It never overrides the F2 peer-identity refusals: a record that names a
// different real peer, or a fresh read showing the named host holds no replica, still refuses, so a forced cancel can never name the wrong host.
func cancelPeerVerdict(realPeer uuid.UUID, hasRecord bool, named uuid.UUID, seen seenVM, force bool) error {
	if hasRecord {
		if realPeer != named {
			return apperr.Conflict(CodeReplicaPeerMismatch, "The host named is not this virtual machine's replica host. Canceling names the host it was replicated to; name that host.")
		}
		return nil
	}
	if !seen.Known {
		if force {
			return nil
		}
		return apperr.Conflict(CodeReplicaStateUnknown, "There is no record of this virtual machine's replication to that host, and it has not been read in the last few minutes. Open its Replication section, wait for it to be read, and try again.")
	}
	if seen.Mode == "none" || seen.Mode == "" {
		return apperr.Conflict(CodeReplicaPeerMismatch, "The host named has no replica of this virtual machine, so it is not its replica host.")
	}
	return nil
}

// staleAgainstRecords downgrades a read of the replica host that is not strictly newer than the newest replica record of either host: a record
// that settled or was made after the read means the host moved on from what the read showed, so the records decide (F3).
func staleAgainstRecords(seen seenVM, snapAgeTx time.Duration, recs []replicaRecord) seenVM {
	if seen.Known && snapAgeTx >= newestRecordAge(recs) {
		seen.Known = false
	}
	return seen
}

// newestRecordAge is the age (by the transaction's clock) of the newest of these records; hugeAge when there are none.
func newestRecordAge(recs []replicaRecord) time.Duration {
	newest := hugeAge
	for _, r := range recs {
		if r.Age < newest {
			newest = r.Age
		}
	}
	return newest
}

// realReplicaPeer is the other host of this virtual machine's newest EasyRMM replica relationship in which host takes part (as the host or the
// peer). ok is false when no such record exists.
func realReplicaPeer(ctx context.Context, tx pgx.Tx, vm string, host uuid.UUID) (uuid.UUID, bool, error) {
	var device uuid.UUID
	var peers []uuid.UUID
	err := tx.QueryRow(ctx, `SELECT device_id, peer_device_ids FROM hyperv_operations
		WHERE kind IN ('replica_enable', 'replica_failover_planned', 'replica_reverse') AND lower(vm_id) = $1
		  AND (device_id = $2 OR $2 = ANY (peer_device_ids))
		ORDER BY created_at DESC, id LIMIT 1`, vm, host).Scan(&device, &peers)
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, false, nil
	}
	if err != nil {
		return uuid.Nil, false, err
	}
	if device != host {
		return device, true, nil
	}
	if len(peers) > 0 {
		return peers[0], true, nil
	}
	return uuid.Nil, false, nil
}

// newestOpAge is the age (by the transaction's clock) of the newest Hyper-V operation of either host, open or settled; hugeAge when there is
// none. The switch-over requires its read of the primary to be newer than this, so a read taken before a recent operation is not trusted (F1).
func newestOpAge(ctx context.Context, tx pgx.Tx, a, b uuid.UUID) (time.Duration, error) {
	hosts := []uuid.UUID{a, b}
	var age *float64
	if err := tx.QueryRow(ctx, `SELECT extract(epoch FROM now() - max(coalesce(settled_at, created_at)))::float8
		FROM hyperv_operations WHERE device_id = ANY($1::uuid[]) OR peer_device_ids && $1::uuid[]`, hosts).Scan(&age); err != nil {
		return 0, err
	}
	if age == nil {
		return hugeAge, nil
	}
	return dur(*age), nil
}

func boolParam(m map[string]any, k string) bool {
	v, _ := m[k].(bool)
	return v
}

// hasAck says the request carries this exact extra confirmation (winmod.OperationRequest.Acks).
func hasAck(acks []string, want string) bool {
	for _, a := range acks {
		if a == want {
			return true
		}
	}
	return false
}

// replicaDetail is what a record keeps of a replica request: the part of it a later request reads (the mode of a planned failover).
func replicaDetail(req winmod.OperationRequest) map[string]any {
	d := map[string]any{}
	switch req.Action.Name {
	case replicaPlanned:
		mode := str(req.Params, "mode")
		if mode == "" {
			mode = modePrepare
		}
		d["mode"] = mode
	case replicaReverse:
		d["switchOver"] = boolParam(req.Params, "switchOver")
	case replicaUnplanned:
		d["recoveryPointId"] = str(req.Params, "recoveryPointId")
		d["startVm"] = boolParam(req.Params, "startVm")
	}
	return d
}

// replicaPeer is the other host's row.
type replicaPeer struct {
	name string
	site uuid.UUID
}

// checkReplicaPeerRecord checks that the other host is a device of this organization that the caller may also use this action on: the
// permission is asked at the other host's site as well, so that a person who may manage one site cannot reach into another.
func (s *Service) checkReplicaPeerRecord(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID) (replicaPeer, error) {
	dev := req.Device
	var org uuid.UUID
	var p replicaPeer
	switch err := tx.QueryRow(ctx, `SELECT organization_id, site_id, name FROM devices WHERE id = $1`, peer).Scan(&org, &p.site, &p.name); {
	case errors.Is(err, pgx.ErrNoRows) || (err == nil && org != dev.Org):
		return p, apperr.Invalid("params.peerDeviceId", "That computer was not found in this organization.")
	case err != nil:
		return p, err
	}
	if !req.Caller.Can(req.Action.Permission, rbac.Site(org, p.site)) {
		return p, apperr.Forbidden()
	}
	return p, nil
}

// checkReplicaPeerLive checks the other host answers: online, with the agent that carries the host side, no restart counting down, no armed
// device change, and read as a Hyper-V host. A cancel does not ask for it (it needs nothing of the other host).
func (s *Service) checkReplicaPeerLive(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID) error {
	if err := s.requireOnline(ctx, tx, peer, codePeerOffline); err != nil {
		return err
	}
	if err := s.requireAgent(ctx, tx, peer); err != nil {
		return err
	}
	// An armed device change on the other host (a firewall change that may revert) forbids the operation there too.
	if err := s.checkChange(ctx, tx, peer, req); err != nil {
		return err
	}
	if err := s.restartPending(ctx, tx, peer); err != nil {
		return err
	}
	var hv bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.inventory')`, peer).Scan(&hv); err != nil {
		return err
	}
	if !hv {
		return apperr.Conflict("peer_not_hyperv", "The other computer has not been read as a Hyper-V host. Open its Hyper-V page first.")
	}
	return nil
}

// checkReplicaServer says the replica server a request names is the other host: a short name is the first label of the host's name; a name with
// dots must be the full name the host itself reported (its Replication read), so that "hv2.attacker.example" is never taken for "hv2".
func checkReplicaServer(server, device, fqdn string) error {
	mismatch := apperr.Conflict("replica_server_mismatch", "The replica server's name is not the other host's. Use that host's name, or its full name.")
	if !strings.Contains(server, ".") {
		if serverIsHost(server, device, "") {
			return nil
		}
		return mismatch
	}
	if fqdn == "" && strings.Contains(device, ".") {
		fqdn = device
	}
	switch {
	case fqdn == "":
		return apperr.Conflict(CodeReplicaServer, "The other host's full name is not known yet. Use its short name, or open its Replication section so that it is read, and try again.")
	case !serverIsHost(server, device, fqdn):
		return mismatch
	}
	return nil
}

// serverIsHost says a server name is the host of this device: a name with dots must equal the host's own full name (fqdn); a short name must
// equal the first label of the device's name. Comparing only the first label of a dotted name would take another domain's host for this one.
func serverIsHost(server, device, fqdn string) bool {
	if strings.Contains(server, ".") {
		return fqdn != "" && strings.EqualFold(server, fqdn)
	}
	return strings.EqualFold(server, strings.SplitN(device, ".", 2)[0])
}

// seenVM is one VM's replication on one host as the server last read it (the host-wide replica_status): Known is false when there is no
// fresh read, or the read was cut before the VM.
type seenVM struct {
	Known              bool
	Mode, State, Power string
}

type seenRow struct {
	ID    string `json:"id"`
	State string `json:"state"`
	Mode  string `json:"mode"`
	Power string `json:"power"`
}

// replicaHost is the server's last read of a host's replication. Fresh (the general five-minute window, by the transaction's clock) is enough
// for a cancel and for listing a test replica; the switch-over judges the age itself, by the real clock, against a tighter window (F1).
type replicaHost struct {
	Fresh bool
	Has   bool
	// AgeTx is the read's age by the transaction's clock (now(), consistent with the ages of the records); AgeReal is its age by the real clock
	// (clock_timestamp), which a long wait for the host lock does not move. Both are huge when there is no read.
	AgeTx, AgeReal time.Duration
	FQDN           string
	Truncated      bool
	VMs            []seenRow
}

// hugeAge stands for "no reading" (or no record): older than any real age, so a freshness test always fails and a recency test is vacuous.
const hugeAge = time.Duration(1) << 62

func dur(seconds float64) time.Duration { return time.Duration(seconds * float64(time.Second)) }

// readReplicaHost reads the stored host-wide replica_status of a device, with its age by both the transaction's clock and the real clock.
func readReplicaHost(ctx context.Context, tx pgx.Tx, device uuid.UUID) (replicaHost, error) {
	var data []byte
	var ageTx, ageReal float64
	err := tx.QueryRow(ctx, `SELECT data, extract(epoch FROM now() - taken_at)::float8, extract(epoch FROM clock_timestamp() - taken_at)::float8
		FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.replica_status' AND params_hash = ''`, device).Scan(&data, &ageTx, &ageReal)
	if errors.Is(err, pgx.ErrNoRows) {
		return replicaHost{AgeTx: hugeAge, AgeReal: hugeAge}, nil
	}
	if err != nil {
		return replicaHost{AgeTx: hugeAge, AgeReal: hugeAge}, err
	}
	var st struct {
		Host *struct {
			FQDN      string    `json:"fqdn"`
			Truncated bool      `json:"truncated"`
			VMs       []seenRow `json:"vms"`
		} `json:"host"`
	}
	if json.Unmarshal(data, &st) != nil || st.Host == nil {
		return replicaHost{AgeTx: hugeAge, AgeReal: hugeAge}, nil //nolint:nilerr // an unreadable snapshot is no evidence: the records decide
	}
	h := replicaHost{Has: true, AgeTx: dur(ageTx), AgeReal: dur(ageReal), FQDN: st.Host.FQDN, Truncated: st.Host.Truncated, VMs: st.Host.VMs}
	h.Fresh = h.AgeTx <= SeenMaxAge
	return h, nil
}

// seen is the VM's replication on the host: unknown without a fresh read; a VM a complete read does not list has no replication.
func (h replicaHost) seen(vm string) seenVM {
	if !h.Fresh {
		return seenVM{}
	}
	for _, r := range h.VMs {
		if strings.EqualFold(r.ID, vm) {
			return seenVM{Known: true, Mode: r.Mode, State: r.State, Power: r.Power}
		}
	}
	if h.Truncated {
		return seenVM{}
	}
	return seenVM{Known: true, Mode: "none"}
}

// hasTest says a fresh read of the host lists a test replica.
func (h replicaHost) hasTest() bool {
	if !h.Fresh {
		return false
	}
	for _, r := range h.VMs {
		if r.Mode == "test_replica" {
			return true
		}
	}
	return false
}

// replicaRecord is one replica operation of a VM between two hosts. FailOver is the state of the record's fail_over step ("" when it has
// none); Age is the time since it settled (or was made, while open).
type replicaRecord struct {
	Kind     string
	State    string
	Host     uuid.UUID
	Mode     string
	Switch   bool
	FailOver string
	Age      time.Duration
}

// recentReplicaRecords reads the newest records of replica operations on this VM that name both hosts (either as the host or as the peer),
// newest first. With b the nil UUID it reads those of the one host a (as the host or as the peer).
func recentReplicaRecords(ctx context.Context, tx pgx.Tx, vm string, a, b uuid.UUID) ([]replicaRecord, error) {
	where, args := `(device_id = $2 OR $2 = ANY (peer_device_ids))`, []any{vm, a}
	if b != uuid.Nil {
		where, args = `((device_id = $2 AND $3 = ANY (peer_device_ids)) OR (device_id = $3 AND $2 = ANY (peer_device_ids)))`, []any{vm, a, b}
	}
	rows, err := tx.Query(ctx, `SELECT kind, state, device_id, detail, steps, extract(epoch FROM now() - coalesce(settled_at, created_at))::float8 FROM hyperv_operations
		WHERE kind IN ('replica_enable', 'replica_failover_planned', 'replica_reverse') AND lower(vm_id) = $1 AND `+where+`
		ORDER BY created_at DESC, id LIMIT 8`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []replicaRecord
	for rows.Next() {
		var r replicaRecord
		var detail, steps []byte
		var age float64
		if err := rows.Scan(&r.Kind, &r.State, &r.Host, &detail, &steps, &age); err != nil {
			return nil, err
		}
		var d struct {
			Mode   string `json:"mode"`
			Switch bool   `json:"switchOver"`
		}
		if json.Unmarshal(detail, &d) != nil {
			return nil, errors.New("hyperv: a replica record's detail is not readable")
		}
		r.Mode, r.Switch = d.Mode, d.Switch
		var st []entryStep
		if json.Unmarshal(steps, &st) == nil {
			for _, s := range st {
				if s.Name == "fail_over" {
					r.FailOver = s.State
				}
			}
		}
		r.Age = time.Duration(age * float64(time.Second))
		out = append(out, r)
	}
	return out, rows.Err()
}

// effect is what a reverse record did to the replica host.
type effect int

const (
	// effNone: it changed nothing (it never started, was rolled back, or never reached its fail_over step).
	effNone effect = iota
	// effSwitched: it finished; the replica host holds the virtual machine.
	effSwitched
	// effUnknown: it ended some other way after its failover began (failed, closed, abandoned, lost): the record cannot say what the host holds.
	effUnknown
)

func reverseEffect(r replicaRecord) effect {
	switch r.State {
	case StateNotStarted, StateRolledBack:
		return effNone
	case StateSucceeded:
		return effSwitched
	}
	switch r.FailOver {
	case "pending", "skipped", "rolled_back":
		return effNone
	}
	return effUnknown
}

// failoverOrder is the pure rule of a planned failover. what is "switch" (replica_reverse with switchOver: dev is the replica host, peer the
// primary) or "cancel" (replica_failover_planned in mode cancel: this device is the primary, peer the replica host). recs are the newest records of
// the VM between the two hosts, newest first; other is the REAL replication of the VM on the peer, as the server last read it.
//
// The decision rests on real state, never on the terminal state of a record alone. A cancel is a local Stop-VMFailover on the primary that the
// primary's own table allows only while it really is prepared; so the server refuses it only when the replica host has switched over (or may
// have, when nothing fresh says otherwise). A switch-over needs a succeeded preparation that is not stale AND a primary that really is
// prepared for failover and off.
func failoverOrder(what string, recs []replicaRecord, peer uuid.UUID, other seenVM, readAgeTx, readAgeReal, newestOpAgeTx time.Duration, force bool) error {
	switch what {
	case "switch":
		return switchOrder(recs, peer, other, readAgeTx, readAgeReal, newestOpAgeTx)
	case modeCancel:
		return cancelOrder(recs, other, force)
	}
	return nil
}

// switchOrder is the rule of the switch-over (replica_reverse with switchOver): dev is the replica host, peer the primary. readAgeTx and
// readAgeReal are the age of the server's read of the primary (by the transaction's and the real clock); newestOpAgeTx the age of the newest
// operation of either host.
func switchOrder(recs []replicaRecord, primary uuid.UUID, seen seenVM, readAgeTx, readAgeReal, newestOpAgeTx time.Duration) error {
	// The newest record that matters: a reverse that did not finish changes nothing for a switch-over (the replica host's own table refuses a
	// second failover over a failed-over copy), a finished one ended the planned failover.
	var last *replicaRecord
	for i := range recs {
		if recs[i].Kind == kindReplicaReverse && reverseEffect(recs[i]) != effSwitched {
			continue
		}
		last = &recs[i]
		break
	}
	if last == nil || last.Kind != kindReplicaPlanned || last.State != StateSucceeded || last.Mode != modePrepare || last.Host != primary {
		return apperr.Conflict(CodeFailoverNotPrepared, "The primary has not been prepared for this failover. Prepare it on the primary host first (a planned failover starts there), and wait for it to finish.")
	}
	if last.Age > PreparedMaxAge {
		return apperr.Conflict(CodeFailoverStale, "The preparation of the primary is more than an hour old. Cancel it on the primary host (and prepare again), so that the failover runs from a copy that is up to date.")
	}
	if !seen.Known {
		return apperr.Conflict(CodeReplicaStateUnknown, "The primary's replication has not been read in the last few minutes. Open its Replication section, wait for it to be read, and fail over again. A failover is never started on a record alone.")
	}
	// F1: the failover rests on a reading of the primary taken at execution time, not on the preparation record. The read must be fresh on the
	// real clock, and newer than both the preparation and any later operation of either host; otherwise the primary could have been canceled
	// outside EasyRMM since the read, and switching over would raise a stale copy while the primary runs (split brain).
	if readAgeReal > SwitchSeenMaxAge || readAgeTx >= last.Age || readAgeTx >= newestOpAgeTx {
		return apperr.Conflict(CodeReplicaStateUnknown, "The primary's replication must be read again right before the failover: it was last read too long ago, or before the preparation. Open its Replication section, let it refresh, and fail over again, so a stale copy is not raised.")
	}
	if seen.Mode != "primary" || seen.State != "prepared_for_failover" {
		return apperr.Conflict(CodeFailoverNotPrepared, "The primary is not prepared for failover any more (its replication is \""+seen.Mode+"\", \""+seen.State+"\"). Prepare it again.")
	}
	if seen.Power != "off" {
		return apperr.Conflict(CodeFailoverNotPrepared, "The virtual machine on the primary is not off. A failover would run two copies. Prepare the primary again.")
	}
	return nil
}

// cancelOrder is the rule of a cancel (Stop-VMFailover on the primary). force is the break-glass acknowledgement (F6, ADR-0117): it overrides
// ONLY the can't-confirm (unknown) refusals — an ambiguous fresh read, or a reverse record that did not end cleanly with no fresh read — so a
// prepared primary can be recovered while the partner host is down. It NEVER overrides positive evidence that the partner switched over (a fresh
// read showing it is primary/failed over, or a settled reverse record): canceling then would knowingly run two copies.
func cancelOrder(recs []replicaRecord, seen seenVM, force bool) error {
	if seen.Known {
		switch {
		case seen.Mode == "primary" || strings.HasPrefix(seen.State, "failed_over"):
			return apperr.Conflict(CodeFailoverSwitched, "The replica host has failed over (its replication is \""+seen.Mode+"\", \""+seen.State+"\"), so canceling here would run two copies. Finish the failover there (reverse the replication), or cancel its failover on that host first.")
		case seen.Mode == "replica" || seen.Mode == "none" || seen.Mode == "":
			return nil
		}
		if force {
			return nil
		}
		return apperr.Conflict(CodeReplicaStateUnknown, "The replica host's replication is \""+seen.Mode+"\", \""+seen.State+"\", which does not show whether it has failed over. Look at it first.")
	}
	// No fresh read of the replica host: the records of the switch-over after the preparation say whether it began.
	for _, r := range recs {
		if r.Kind != kindReplicaReverse {
			break
		}
		switch reverseEffect(r) {
		case effSwitched:
			return apperr.Conflict(CodeFailoverSwitched, "The failover has been completed on the other host, so it cannot be canceled from here.")
		case effUnknown:
			if force {
				return nil
			}
			return apperr.Conflict(CodeReplicaStateUnknown, "The failover on the other host did not end cleanly, and the server has no recent read of that host to see whether it switched over. Bring that host online, open its Replication section, and try again. Canceling is never done on a guess.")
		}
	}
	return nil
}

// checkReplicaPlain is the preflight of the plain replica actions that could break a planned failover that is in flight, which a script
// cannot see (the other half of it is on another host): removing, suspending, resuming or resynchronizing a replication, and starting a test
// failover. Stopping a test is always allowed.
func (s *Service) checkReplicaPlain(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	if req.Action.Name == replicaTest && str(req.Params, "mode") == "stop" {
		return winmod.OperationCheck{}, nil
	}
	if err := lockHost(ctx, tx, req.Device.ID); err != nil {
		return winmod.OperationCheck{}, err
	}
	recs, err := recentReplicaRecords(ctx, tx, strings.ToLower(str(req.Params, "vmId")), req.Device.ID, uuid.Nil)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	if failoverInFlight(recs) {
		return winmod.OperationCheck{}, apperr.Conflict(CodeReplicaInFlight, "A planned failover of this virtual machine is in progress (prepared, or being switched over). Finish it, or cancel it on the primary host, before changing, removing or testing the replication.")
	}
	return winmod.OperationCheck{}, nil
}

// failoverInFlight: the newest record that says so shows a preparation that no cancel and no finished switch-over has followed, or an open one.
func failoverInFlight(recs []replicaRecord) bool {
	for _, r := range recs {
		switch r.Kind {
		case kindReplicaPlanned:
			switch {
			case IsOpen(r.State):
				return true
			case r.State == StateSucceeded && r.Mode == modePrepare:
				return r.Age <= PreparedMaxAge
			case r.State == StateSucceeded:
				return false
			}
		case kindReplicaReverse:
			if IsOpen(r.State) {
				return true
			}
			switch reverseEffect(r) {
			case effSwitched:
				return false
			case effUnknown:
				return true
			}
		default:
			return false
		}
	}
	return false
}
