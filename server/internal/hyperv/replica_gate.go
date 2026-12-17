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
)

// The server's half of Hyper-V Replica (wave 2, WP-R). Four operations reach it: replica_configure_host and replica_enable, which replicate
// over Kerberos and HTTP and so need the organization's opt-in (CheckUnencryptedReplica, in the job's transaction, before a job exists),
// and replica_failover_planned and replica_reverse, the two halves of a planned failover. Three of the four touch two hosts: the other one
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
//     So a preparation that was cancelled outside EasyRMM can never raise an old copy on the replica host while the primary runs.

const (
	replicaConfigure = "hyperv.replica_configure_host"
	replicaEnable    = "hyperv.replica_enable"
	replicaPlanned   = "hyperv.replica_failover_planned"
	replicaReverse   = "hyperv.replica_reverse"
	replicaRemove    = "hyperv.replica_remove"
	replicaTest      = "hyperv.replica_failover_test"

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

	// SeenMaxAge is how old the server's read of a host's replication (the host-wide replica_status) may be for a failover decision to rest on
	// it. A tab that is open reads it at least every two minutes; every replica operation drops it, so it is read again after one.
	SeenMaxAge = 5 * time.Minute
	// PreparedMaxAge is how long a succeeded preparation lets the replica host switch over. After it the primary is cancelled (or prepared
	// again): a primary left off and prepared for longer is a mistake that should be looked at, not carried on.
	PreparedMaxAge = time.Hour
)

// isReplicaOperation says a request is one of the four replica operations.
func isReplicaOperation(name string) bool {
	switch name {
	case replicaConfigure, replicaEnable, replicaPlanned, replicaReverse:
		return true
	}
	return false
}

// replicaNeedsOptIn: the actions that set up replication over Kerberos and HTTP.
func replicaNeedsOptIn(name string) bool { return name == replicaConfigure || name == replicaEnable }

// replicaGuarded: the plain actions that reach the gate only to be refused when they would break a planned failover in flight (the other
// host's half of it is a record of another device, which a script cannot see).
func replicaGuarded(name string) bool { return name == replicaRemove || name == replicaTest }

// replicaTwoHost: the actions that name another Hyper-V host.
func replicaTwoHost(name string) bool {
	return name == replicaEnable || name == replicaPlanned || name == replicaReverse
}

// replicaData is what a replica request adds to its record: the peer host, what the console showed (detail) and what the audit rows say.
type replicaData struct {
	peers  []uuid.UUID
	detail map[string]any
	audit  map[string]any
}

// apply writes the peer and the detail of the record, in the job's transaction, before the audit row of the record is written, so that the
// row is written for both hosts.
func (r *replicaData) apply(ctx context.Context, tx pgx.Tx, id uuid.UUID) error {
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
	rd := &replicaData{detail: map[string]any{}, audit: map[string]any{}}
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
		first, second := dev.ID, peer
		if peer.String() < dev.ID.String() {
			first, second = peer, dev.ID
		}
		if err := lockHost(ctx, tx, first); err != nil {
			return winmod.OperationCheck{}, err
		}
		if err := lockHost(ctx, tx, second); err != nil {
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
		d.replica = rd
	}
	return chk, nil
}

// checkReplicaTwoHosts is the part of the preflight that concerns the other host. A cancel of a preparation is a local act on the primary
// (Stop-VMFailover), so it does not need the replica host to be online or to answer: it is refused only for what the replica host's real state,
// or the records when that cannot be read, say about a switch-over.
func (s *Service) checkReplicaTwoHosts(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID, rd *replicaData) error {
	a, dev := req.Action, req.Device
	cancel := a.Name == replicaPlanned && str(req.Params, "mode") == modeCancel
	p, err := s.checkReplicaPeerRecord(ctx, tx, req, peer)
	if err != nil {
		return err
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
	if err := s.checkReplicaPeerBusy(ctx, tx, req, peer); err != nil {
		return err
	}
	if server := str(req.Params, "replicaServer"); server != "" {
		if err := checkReplicaServer(server, p.name, peerHost.FQDN); err != nil {
			return err
		}
	}
	rd.peers = []uuid.UUID{peer}
	rd.audit["peer"] = p.name
	var kind string
	switch {
	case cancel:
		kind = modeCancel
	case a.Name == replicaReverse && boolParam(req.Params, "switchOver"):
		kind = "switch"
	default:
		return nil
	}
	vm := strings.ToLower(str(req.Params, "vmId"))
	recs, err := recentReplicaRecords(ctx, tx, vm, dev.ID, peer)
	if err != nil {
		return err
	}
	if kind == "switch" {
		// The replica host is this one: a test replica on it stops the failover, and Hyper-V would only refuse it halfway.
		local, err := readReplicaHost(ctx, tx, dev.ID)
		if err != nil {
			return err
		}
		if local.hasTest() {
			return apperr.Conflict(CodeReplicaTestOpen, "A test failover is still running on this host. Remove the test virtual machine first (Test the replica, then Remove the test), and fail over after that.")
		}
	}
	return failoverOrder(kind, recs, peer, peerHost.seen(vm))
}

func boolParam(m map[string]any, k string) bool {
	v, _ := m[k].(bool)
	return v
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
	if err := s.checkChange(ctx, tx, peer, req.Action.Name); err != nil {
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

// checkReplicaPeerBusy refuses while the other host has an operation open that names this VM, a host-wide operation, or its replication
// setup (replica_configure, which is not a host-wide kind).
func (s *Service) checkReplicaPeerBusy(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID) error {
	var busy bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations o
		WHERE o.settled_at IS NULL AND (o.device_id = $1 OR $1 = ANY (o.peer_device_ids))
		  AND (left(o.kind, 4) = 'host' OR o.kind = 'replica_configure' OR ($2::text <> '' AND lower(o.vm_id) = $2::text)))`, peer, strings.ToLower(str(req.Params, "vmId"))).Scan(&busy); err != nil {
		return err
	}
	if busy {
		return apperr.Conflict("vm_operation_open", "Another Hyper-V operation is still open on this virtual machine (or the other host). Finish, resume or close it first.")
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

// replicaHost is the server's last read of a host's replication: Fresh when it is no older than SeenMaxAge.
type replicaHost struct {
	Fresh     bool
	FQDN      string
	Truncated bool
	VMs       []seenRow
}

// readReplicaHost reads the stored host-wide replica_status of a device. Its age is judged by the database's clock, which also stamped it.
func readReplicaHost(ctx context.Context, tx pgx.Tx, device uuid.UUID) (replicaHost, error) {
	var data []byte
	var fresh bool
	err := tx.QueryRow(ctx, `SELECT data, taken_at > now() - make_interval(secs => $2) FROM windows_module_snapshots
		WHERE device_id = $1 AND action = 'hyperv.replica_status' AND params_hash = ''`, device, SeenMaxAge.Seconds()).Scan(&data, &fresh)
	if errors.Is(err, pgx.ErrNoRows) {
		return replicaHost{}, nil
	}
	if err != nil {
		return replicaHost{}, err
	}
	var st struct {
		Host *struct {
			FQDN      string    `json:"fqdn"`
			Truncated bool      `json:"truncated"`
			VMs       []seenRow `json:"vms"`
		} `json:"host"`
	}
	if json.Unmarshal(data, &st) != nil || st.Host == nil {
		return replicaHost{}, nil //nolint:nilerr // an unreadable snapshot is no evidence: the decision then rests on the records
	}
	return replicaHost{Fresh: fresh, FQDN: st.Host.FQDN, Truncated: st.Host.Truncated, VMs: st.Host.VMs}, nil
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
func failoverOrder(what string, recs []replicaRecord, peer uuid.UUID, other seenVM) error {
	switch what {
	case "switch":
		return switchOrder(recs, peer, other)
	case modeCancel:
		return cancelOrder(recs, other)
	}
	return nil
}

func switchOrder(recs []replicaRecord, primary uuid.UUID, seen seenVM) error {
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
	if seen.Mode != "primary" || seen.State != "prepared_for_failover" {
		return apperr.Conflict(CodeFailoverNotPrepared, "The primary is not prepared for failover any more (its replication is \""+seen.Mode+"\", \""+seen.State+"\"). Prepare it again.")
	}
	if seen.Power != "off" {
		return apperr.Conflict(CodeFailoverNotPrepared, "The virtual machine on the primary is not off. A failover would run two copies. Prepare the primary again.")
	}
	return nil
}

func cancelOrder(recs []replicaRecord, seen seenVM) error {
	if seen.Known {
		switch {
		case seen.Mode == "primary" || strings.HasPrefix(seen.State, "failed_over"):
			return apperr.Conflict(CodeFailoverSwitched, "The replica host has failed over (its replication is \""+seen.Mode+"\", \""+seen.State+"\"), so cancelling here would run two copies. Finish the failover there (reverse the replication), or cancel its failover on that host first.")
		case seen.Mode == "replica" || seen.Mode == "none" || seen.Mode == "":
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
			return apperr.Conflict(CodeFailoverSwitched, "The failover has been completed on the other host, so it cannot be cancelled from here.")
		case effUnknown:
			return apperr.Conflict(CodeReplicaStateUnknown, "The failover on the other host did not end cleanly, and the server has no recent read of that host to see whether it switched over. Bring that host online, open its Replication section, and try again. Cancelling is never done on a guess.")
		}
	}
	return nil
}

// checkReplicaPlain is the preflight of the two plain replica actions that could break a planned failover that is in flight, which a script
// cannot see (the other half of it is on another host): removing a replication, and starting a test failover. Stopping a test is always allowed.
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
		return winmod.OperationCheck{}, apperr.Conflict(CodeReplicaInFlight, "A planned failover of this virtual machine is in progress (prepared, or being switched over). Finish it, or cancel it on the primary host, before removing or testing the replication.")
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
