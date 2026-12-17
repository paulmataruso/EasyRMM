package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The server's half of Hyper-V Replica (wave 2, WP-R). Four operations reach it: replica_configure_host and replica_enable, which replicate
// over Kerberos and HTTP and so need the organization's opt-in (CheckUnencryptedReplica, in the job's transaction, before a job exists),
// and replica_failover_planned and replica_reverse, the two halves of a planned failover. Three of the four touch two hosts: the other one
// is recorded as the operation's peer, so both hosts are held, locked and audited (the schema has peer_device_ids for it; nothing wrote it
// until now).
//
// The (state, action) table is not here: the VM's replication state is read on the computer under its journal's mutex (winmod/hyperv/replica),
// never from a snapshot. What the server can see, and the host cannot, is the other host: the second half of a planned failover is allowed only
// after the first has succeeded, and the first is cancelled only while the second has not started.

const (
	replicaConfigure = "hyperv.replica_configure_host"
	replicaEnable    = "hyperv.replica_enable"
	replicaPlanned   = "hyperv.replica_failover_planned"
	replicaReverse   = "hyperv.replica_reverse"

	// The kinds of the records (winmod/hyperv/replica).
	kindReplicaPlanned = "replica_failover_planned"
	kindReplicaReverse = "replica_reverse"
	modePrepare        = "prepare"
	modeCancel         = "cancel"
	codePeerOffline    = "peer_offline"

	// CodeFailoverNotPrepared and CodeFailoverSwitched are the conflict codes of the order of a planned failover.
	CodeFailoverNotPrepared = "failover_not_prepared"
	CodeFailoverSwitched    = "failover_already_switched"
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
		name, err := s.checkReplicaPeer(ctx, tx, req, peer)
		if err != nil {
			return chk, err
		}
		rd.peers = []uuid.UUID{peer}
		rd.audit["peer"] = name
		if err := s.checkFailoverOrder(ctx, tx, req, peer); err != nil {
			return chk, err
		}
	}
	rd.detail = replicaDetail(req)
	if d, ok := chk.Data.(*opData); ok {
		d.replica = rd
	}
	return chk, nil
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
		sw, _ := req.Params["switchOver"].(bool)
		d["switchOver"] = sw
	}
	return d
}

// checkReplicaPeer checks the other host: another device of the organization, answering, with the agent that carries the host side, a Hyper-V
// host, with no restart counting down and no operation open on this VM (or the host); and, for a request that names the replica server, that it
// is that host. It returns the host's name for the audit.
func (s *Service) checkReplicaPeer(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID) (string, error) {
	dev := req.Device
	var org uuid.UUID
	var name string
	switch err := tx.QueryRow(ctx, `SELECT organization_id, name FROM devices WHERE id = $1`, peer).Scan(&org, &name); {
	case errors.Is(err, pgx.ErrNoRows) || (err == nil && org != dev.Org):
		return "", apperr.Invalid("params.peerDeviceId", "That computer was not found in this organization.")
	case err != nil:
		return "", err
	}
	if err := s.requireOnline(ctx, tx, peer, codePeerOffline); err != nil {
		return "", err
	}
	if err := s.requireAgent(ctx, tx, peer); err != nil {
		return "", err
	}
	// An armed device change on the other host (a firewall change that may revert) forbids the operation there too.
	if err := s.checkChange(ctx, tx, peer, req.Action.Name); err != nil {
		return "", err
	}
	if err := s.restartPending(ctx, tx, peer); err != nil {
		return "", err
	}
	var hv bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.inventory')`, peer).Scan(&hv); err != nil {
		return "", err
	}
	if !hv {
		return "", apperr.Conflict("peer_not_hyperv", "The other computer has not been read as a Hyper-V host. Open its Hyper-V page first.")
	}
	var busy bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations o
		WHERE o.settled_at IS NULL AND (o.device_id = $1 OR $1 = ANY (o.peer_device_ids))
		  AND (left(o.kind, 4) = 'host' OR ($2::text <> '' AND lower(o.vm_id) = $2::text)))`, peer, strings.ToLower(str(req.Params, "vmId"))).Scan(&busy); err != nil {
		return "", err
	}
	if busy {
		return "", apperr.Conflict("vm_operation_open", "Another Hyper-V operation is still open on this virtual machine (or the other host). Finish, resume or close it first.")
	}
	if server := str(req.Params, "replicaServer"); server != "" && !serverIsHost(server, name) {
		return "", apperr.Conflict("replica_server_mismatch", "The replica server's name is not the other host's. Use that host's name, or its full name.")
	}
	return name, nil
}

// serverIsHost says a server name, short or fully qualified, is the host of this device name (also short or fully qualified).
func serverIsHost(server, device string) bool {
	return strings.EqualFold(strings.SplitN(server, ".", 2)[0], strings.SplitN(device, ".", 2)[0])
}

// replicaRecord is one replica operation of a VM between two hosts.
type replicaRecord struct {
	Kind   string
	State  string
	Host   uuid.UUID
	Mode   string
	Switch bool
}

// recentReplicaRecords reads the newest records of replica operations on this VM that name both hosts (either as the host or as the peer),
// newest first.
func recentReplicaRecords(ctx context.Context, tx pgx.Tx, vm string, a, b uuid.UUID) ([]replicaRecord, error) {
	rows, err := tx.Query(ctx, `SELECT kind, state, device_id, detail FROM hyperv_operations
		WHERE kind IN ('replica_enable', 'replica_failover_planned', 'replica_reverse') AND lower(vm_id) = $1
		  AND ((device_id = $2 AND $3 = ANY (peer_device_ids)) OR (device_id = $3 AND $2 = ANY (peer_device_ids)))
		ORDER BY created_at DESC, id LIMIT 8`, vm, a, b)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []replicaRecord
	for rows.Next() {
		var r replicaRecord
		var detail []byte
		if err := rows.Scan(&r.Kind, &r.State, &r.Host, &detail); err != nil {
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
		out = append(out, r)
	}
	return out, rows.Err()
}

// checkFailoverOrder is the server's rule of a planned failover, which the host cannot see: switching over is allowed only right after the
// primary's preparation succeeded, and the preparation is cancelled only while nothing has switched over. last is the newest replica record of
// the VM between the two hosts (newest first).
func (s *Service) checkFailoverOrder(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID) error {
	var kind string
	switch req.Action.Name {
	case replicaPlanned:
		if str(req.Params, "mode") != modeCancel {
			return nil
		}
		kind = modeCancel
	case replicaReverse:
		if sw, _ := req.Params["switchOver"].(bool); !sw {
			return nil
		}
		kind = "switch"
	default:
		return nil
	}
	recs, err := recentReplicaRecords(ctx, tx, strings.ToLower(str(req.Params, "vmId")), req.Device.ID, peer)
	if err != nil {
		return err
	}
	return failoverOrder(kind, recs, req.Device.ID, peer)
}

// notSwitched says a reverse operation changed nothing on the replica: it never started, or it was rolled back before the failover.
func notSwitched(r replicaRecord) bool {
	return r.Kind == kindReplicaReverse && (r.State == "not_started" || r.State == "rolled_back")
}

// failoverOrder is the pure rule. what is "switch" (replica_reverse with switchOver: this host is the replica, peer the primary) or "cancel"
// (replica_failover_planned in mode cancel: this host is the primary, peer the replica). recs are the newest records of the VM between the two
// hosts, newest first; a reverse that changed nothing is skipped, so a failover rolled back before it switched leaves the preparation in force.
func failoverOrder(what string, recs []replicaRecord, dev, peer uuid.UUID) error {
	var last *replicaRecord
	for i := range recs {
		if !notSwitched(recs[i]) {
			last = &recs[i]
			break
		}
	}
	prepared := last != nil && last.Kind == kindReplicaPlanned && last.State == "succeeded" && last.Mode == modePrepare
	switch what {
	case "switch":
		if !prepared || last.Host != peer {
			return apperr.Conflict(CodeFailoverNotPrepared, "The primary has not been prepared for this failover. Prepare it on the primary host first (a planned failover starts there), and wait for it to finish.")
		}
	case modeCancel:
		if last != nil && last.Kind == kindReplicaReverse {
			return apperr.Conflict(CodeFailoverSwitched, "The failover has started on the other host, so it cannot be cancelled from here.")
		}
		if !prepared || last.Host != dev {
			return apperr.Conflict(CodeFailoverNotPrepared, "There is no prepared failover of this virtual machine to cancel.")
		}
	}
	return nil
}
