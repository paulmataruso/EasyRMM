package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"regexp"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/migrate"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/trust"
)

// The move between two hosts (ADR-0115 section 3; W3-3b). checkPair has bound the halves and run the generic preflight; checkMove adds what
// a move needs of both hosts (section 1.4), for both halves, and injects what the hosts are told by the server only:
//
//   - _destination: the destination's full name as it reported itself (its host_trust_status read), never a name from the request;
//   - _receive (the send only): what the receive recorded on the destination (its folder, the switch each adapter meets there) and the
//     space it reserved, so the source refuses a VM bigger than what was reserved (Hyper-V does not check the space, S3);
//   - _requireEncryption: the organization refuses unencrypted traffic, so each host checks its own part (the SMB option, SMB encryption).
//
// Everything is read from the hosts' own recent reads, which the console takes while its wizard is open; a missing or old read is a
// refusal where the rule needs it, never a guess.

const (
	CodeNotSameDomain         = "not_same_domain"
	CodeVMSessionOpen         = "vm_session_open"
	CodeUnencryptedMigration  = "unencrypted_migration_refused"
	CodeMigrationStateUnknown = "migration_state_unknown"
	CodeReplicationEnabled    = "replication_enabled"

	// MigrationEncryptionWarning is what the audit rows of a move say when the organization allows unencrypted traffic.
	MigrationEncryptionWarning = "The organization allows unencrypted migration traffic: the virtual machine's memory and disks may cross the network unencrypted."
)

// hostNamePattern is a computer's DNS name as the destination may be given to Hyper-V (the host script checks it again).
var hostNamePattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$`)

// isMove says the action is a half of a move.
func isMove(name string) bool { return name == migrate.ReceiveAction || name == migrate.SendAction }

// moveHosts are the two hosts of a move: A, where the VM is, and B, where it goes.
type moveHosts struct{ source, dest uuid.UUID }

func hostsOf(req winmod.OperationRequest, peer uuid.UUID) moveHosts {
	if req.Action.Pair != nil && req.Action.Pair.Role == winmod.PairReceive {
		return moveHosts{source: peer, dest: req.Device.ID}
	}
	return moveHosts{source: req.Device.ID, dest: peer}
}

// readStatusOf is a host's own recent report of itself (host_trust_status), or nil when it is missing, old or not a domain member's.
func readStatusOf(ctx context.Context, tx pgx.Tx, device uuid.UUID) (*trust.Status, error) {
	st, err := readFresh[trust.Status](ctx, tx, device, trust.ActionStatus, "")
	if err != nil || st == nil || !st.DomainMember || st.ComputerName == "" {
		return nil, err
	}
	return st, nil
}

// fqdnOf is the name the source gives Hyper-V for the destination: its computer name and domain, as it reported them.
func fqdnOf(st *trust.Status) string {
	name := st.ComputerName
	if st.Domain != "" {
		name += "." + st.Domain
	}
	if !hostNamePattern.MatchString(name) {
		return ""
	}
	return name
}

func stateUnknown(what string) error {
	return apperr.Conflict(CodeMigrationStateUnknown, "The server has no recent read of "+what+", so it cannot check the move. Keep the wizard open until both hosts are read (both must be online), and try again. Nothing was started.")
}

// checkMove is section 1.4 for a move, after checkPair's own checks, in the same transaction. names are the two hosts' names (A, B).
func (s *Service) checkMove(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID, chk *winmod.OperationCheck) error {
	h := hostsOf(req, peer)
	vm := strings.ToLower(str(req.Params, "vmId"))
	src, err := readStatusOf(ctx, tx, h.source)
	if err != nil {
		return err
	}
	dst, err := readStatusOf(ctx, tx, h.dest)
	if err != nil {
		return err
	}
	if src == nil || dst == nil {
		return stateUnknown("both hosts' domain membership (their Migration card)")
	}
	if !strings.EqualFold(src.Domain, dst.Domain) {
		return apperr.Conflict(CodeNotSameDomain, "The two hosts are not in the same Active Directory domain ("+src.Domain+" and "+dst.Domain+"). A virtual machine moves only between hosts of one domain.")
	}
	dest := fqdnOf(dst)
	if dest == "" {
		return stateUnknown("the other host's full name")
	}
	audit := map[string]any{"destination": dest}
	allowed, err := s.allowsUnencrypted(ctx, tx, req.Device.Org)
	if err != nil {
		return err
	}
	if allowed {
		audit["warning"] = MigrationEncryptionWarning
	} else if err := requireEncryptedMove(ctx, tx, h, dst); err != nil {
		return err
	}
	if err := checkSessions(ctx, tx, h.source, vm); err != nil {
		return err
	}
	rep, err := readReplicaHost(ctx, tx, h.source)
	if err != nil {
		return err
	}
	if seen := rep.seen(vm); seen.Known && seen.Mode != "none" {
		return apperr.Conflict(CodeReplicationEnabled, "This virtual machine is replicated. A replicated virtual machine is moved to its replica host by a planned failover, not by a move. Remove the replication first to move it elsewhere.")
	}
	if err := s.RequireTPMOpenable(ctx, tx, TPMCheck{Source: h.source, Destination: h.dest, VMID: vm, Code: CodeTPMDestinationCannotOpen}); err != nil {
		return err
	}
	if chk.Inject == nil {
		chk.Inject = map[string]any{}
	}
	chk.Inject[migrate.ParamDestination] = dest
	chk.Inject[paramRequireEncryption] = !allowed
	if req.Action.Pair.Role == winmod.PairSend {
		pairID, err := uuid.Parse(str(req.Params, winmod.ParamPairOpID))
		if err != nil {
			return apperr.Invalid("params.pairOpId", "Send the ID of the move's other half.")
		}
		recv, err := receiveOf(ctx, tx, pairID)
		if err != nil {
			return err
		}
		chk.Inject[migrate.ParamReceive] = recv
	}
	if d, ok := chk.Data.(*opData); ok && d.peer != nil {
		for k, v := range audit {
			d.peer.audit[k] = v
		}
	}
	return nil
}

func (s *Service) allowsUnencrypted(ctx context.Context, tx pgx.Tx, org uuid.UUID) (bool, error) {
	var allowed bool
	err := tx.QueryRow(ctx, `SELECT hyperv_allow_unencrypted_replica FROM organizations WHERE id = $1`, org).Scan(&allowed)
	return allowed, err
}

// requireEncryptedMove is the organization's rule when it refuses unencrypted traffic (section 2.5, proven by S5): both hosts send memory
// over SMB, and the destination requires SMB encryption.
func requireEncryptedMove(ctx context.Context, tx pgx.Tx, h moveHosts, dst *trust.Status) error {
	refused := apperr.Conflict(CodeUnencryptedMigration, "This organization refuses unencrypted migration traffic. A move is encrypted only when both hosts send memory over SMB and the destination requires SMB encryption: set both hosts up that way in their Migration cards, or allow unencrypted traffic in the organization's settings.")
	for _, host := range []uuid.UUID{h.source, h.dest} {
		st, err := readFresh[core.Status](ctx, tx, host, "hyperv.status", "")
		if err != nil {
			return err
		}
		if st == nil || st.Host == nil {
			return stateUnknown("both hosts' migration settings")
		}
		if !strings.EqualFold(st.Host.Migration.Performance, "smb") {
			return refused
		}
	}
	if dst.SMBEncryption == nil {
		return stateUnknown("the destination's SMB encryption")
	}
	if !*dst.SMBEncryption {
		return refused
	}
	return nil
}

// checkSessions refuses while someone has the VM's console open through the source host: it would drop at the handover (section 1.4). A
// guest remote desktop session goes over the guest's own network and is not refused.
func checkSessions(ctx context.Context, tx pgx.Tx, source uuid.UUID, vm string) error {
	var who string
	err := tx.QueryRow(ctx, `SELECT coalesce(u.display_name, '') FROM hyperv_relay_sessions s LEFT JOIN users u ON u.id = s.operator_id
		WHERE s.device_id = $1 AND s.vm_id = $2 AND s.kind = 'console' AND s.state IN ('pending', 'open') ORDER BY s.created_at LIMIT 1`, source, vm).Scan(&who)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if who == "" {
		who = "Someone"
	}
	return apperr.Conflict(CodeVMSessionOpen, who+" has this virtual machine's console open. It would drop when the virtual machine moves: ask them to close it, then try again.")
}

// receivePart is what the send is told of its receive.
type receivePart struct {
	Folder        string        `json:"folder"`
	Switches      []receiveSwap `json:"switches"`
	ReservedBytes int64         `json:"reservedBytes"`
}

type receiveSwap struct {
	AdapterID  string `json:"adapterId"`
	SwitchName string `json:"switchName"`
}

// receiveOf reads, from the receive's record (its journal as last read, which bindSend required within two minutes), the folder, the
// switches and the space it reserved.
func receiveOf(ctx context.Context, tx pgx.Tx, id uuid.UUID) (receivePart, error) {
	var outputs, reserved []byte
	var device uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT outputs, reserved, device_id FROM hyperv_operations WHERE id = $1`, id).Scan(&outputs, &reserved, &device); err != nil {
		return receivePart{}, err
	}
	var outs []struct {
		Kind  string `json:"kind"`
		Value string `json:"value"`
	}
	notReady := apperr.Conflict(CodeReceiveNotReady, "The destination has not recorded its folder yet. Wait a minute and try again. Nothing was started.")
	if json.Unmarshal(outputs, &outs) != nil {
		return receivePart{}, notReady
	}
	r := receivePart{Switches: []receiveSwap{}}
	for _, o := range outs {
		switch o.Kind {
		case "folder":
			r.Folder = o.Value
		case "switch":
			if a, name, ok := strings.Cut(o.Value, "="); ok {
				r.Switches = append(r.Switches, receiveSwap{AdapterID: a, SwitchName: name})
			}
		}
	}
	var res map[string]map[string]int64
	if json.Unmarshal(reserved, &res) == nil {
		for _, b := range res[device.String()] {
			r.ReservedBytes += b
		}
	}
	if r.Folder == "" || r.ReservedBytes <= 0 {
		return receivePart{}, notReady
	}
	return r, nil
}

// checkMoveCheck is the gate of vm_migrate_check, a read on the source: the other host in the organization (with the permission at its
// site), and its full name as it reported it, injected.
func (s *Service) checkMoveCheck(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	peer, err := uuid.Parse(str(req.Params, winmod.ParamPeerDeviceID))
	if err != nil || peer == req.Device.ID {
		return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "Choose the other Hyper-V host.")
	}
	if _, err := s.checkReplicaPeerRecord(ctx, tx, req, peer); err != nil {
		return winmod.OperationCheck{}, err
	}
	dst, err := readStatusOf(ctx, tx, peer)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	if dst == nil || fqdnOf(dst) == "" {
		return winmod.OperationCheck{}, stateUnknown("the other host's domain membership (its Migration card)")
	}
	return winmod.OperationCheck{Inject: map[string]any{migrate.ParamDestination: fqdnOf(dst)}}, nil
}
