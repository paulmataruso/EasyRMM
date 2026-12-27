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
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/cluster"
)

// The moves of a clustered virtual machine (ADR-0115 section 7; W3-8b). A move of a role is a pair like a move between hosts: the
// receive on the target node (B) and the move on the owner node (A). checkPair has bound the halves; checkClusterMove adds what a
// cluster move needs, from each node's own recent cluster_status read, never from a name the request gives:
//
//   - _node (the move only): the target node's name as that node reported it, which the owner node gives the cluster;
//   - _receive (the move only): the virtual switches the receive recorded on the target node.
//
// Both hosts check again before their journals are written.

const (
	CodeNotSameCluster      = "not_same_cluster"
	CodeNodeNotUp           = "node_not_up"
	CodeNodeNotEnrolled     = "node_not_enrolled"
	CodeRoleNotHere         = "role_not_here"
	CodeCAURunning          = "cau_running"
	CodeCAUUnknown          = "cau_unknown"
	CodeClusterStateUnknown = "cluster_state_unknown"
)

// isClusterMove says the action is a half of a move of a clustered role.
func isClusterMove(name string) bool {
	return name == cluster.ReceiveAction || name == cluster.MoveAction
}

// isClusterChange says the action is one the cluster package makes on a clustered virtual machine, so the refusal of every other
// change to a clustered one does not apply to it.
func isClusterChange(name string) bool {
	return isClusterMove(name) || name == cluster.MoveStorageAction
}

func clusterStateUnknown() error {
	return apperr.Conflict(CodeClusterStateUnknown, "The server has no recent read of the cluster from both nodes. Keep the dialog open until both nodes are read (both must be online), and try again. Nothing was started.")
}

// requireEnrolled refuses a target node that runs no EasyRMM agent: it could not be held back from restarting.
func requireEnrolled(ctx context.Context, tx pgx.Tx, node uuid.UUID) error {
	var version *string
	err := tx.QueryRow(ctx, `SELECT agent_version FROM devices WHERE id = $1`, node).Scan(&version)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && version == nil) {
		return apperr.Conflict(CodeNodeNotEnrolled, "The other node runs no EasyRMM agent, so EasyRMM cannot hold its restarts while the virtual machine arrives. Install the agent there first.")
	}
	return err
}

// requireNoOpenOnVM refuses while any computer of the organization has an operation open on the virtual machine: a clustered machine's
// earlier operation may be on a node that is neither end of this one. except are the request's own records.
func requireNoOpenOnVM(ctx context.Context, tx pgx.Tx, org uuid.UUID, vm string, except ...uuid.UUID) error {
	var busy bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations WHERE organization_id = $1 AND settled_at IS NULL
		AND lower(vm_id) = $2 AND NOT (id = ANY ($3)))`, org, strings.ToLower(vm), append([]uuid.UUID{}, except...)).Scan(&busy); err != nil {
		return err
	}
	if busy {
		return apperr.Conflict("vm_operation_open", "Another Hyper-V operation is still open on this virtual machine, on this node or another. Finish, resume or close it first.")
	}
	return nil
}

// sameCluster: both reads are of one cluster, and each node is in the other's list of nodes.
func sameCluster(a, b *cluster.Status) bool {
	if a.State != "ok" || b.State != "ok" || a.Name == "" || !strings.EqualFold(a.Name, b.Name) || strings.EqualFold(a.LocalNode, b.LocalNode) {
		return false
	}
	if a.ID != "" && b.ID != "" && !strings.EqualFold(a.ID, b.ID) {
		return false
	}
	return nodeState(a, b.LocalNode) != "" && nodeState(b, a.LocalNode) != ""
}

// nodeState is the state a read gives a node, or "" when it does not list it.
func nodeState(c *cluster.Status, node string) string {
	for _, n := range c.Nodes {
		if strings.EqualFold(n.Name, node) {
			return n.State
		}
	}
	return ""
}

// clusterFacts is what the gate decides a move of a role from; it is pure, so every refusal is a unit test.
func clusterFacts(src, dst *cluster.Status, group, vm, kind string) error {
	if !sameCluster(src, dst) {
		return apperr.Conflict(CodeNotSameCluster, "The two computers are not two nodes of one failover cluster, by their own reads. A virtual machine's role moves only between nodes of its cluster.")
	}
	if nodeState(src, dst.LocalNode) != "up" || nodeState(dst, dst.LocalNode) != "up" {
		return apperr.Conflict(CodeNodeNotUp, "The other node is down or paused, so nothing is moved to it.")
	}
	var role *cluster.Role
	for i := range src.Roles {
		if strings.EqualFold(src.Roles[i].GroupID, group) {
			role = &src.Roles[i]
		}
	}
	if role == nil || !strings.EqualFold(role.VMID, vm) || !strings.EqualFold(role.OwnerNode, src.LocalNode) {
		return apperr.Conflict(CodeRoleNotHere, "This node does not own the virtual machine's role now. Read the cluster again and start from the node that owns it.")
	}
	if role.State != "online" && (kind == "live" || role.State != "offline") {
		return apperr.Conflict("vm_state", "A live move needs a role that is online; a quick move one that is online or offline. Start a failed role first, or wait until the cluster has finished with it.")
	}
	if (src.CauRunning != nil && *src.CauRunning) || (dst.CauRunning != nil && *dst.CauRunning) {
		return apperr.Conflict(CodeCAURunning, "A Cluster-Aware Updating run is in progress on this cluster. Wait until it has finished.")
	}
	if src.CauRunning == nil || dst.CauRunning == nil {
		return apperr.Conflict(CodeCAUUnknown, "A node cannot say whether a Cluster-Aware Updating run is in progress, so nothing is moved. Check Cluster-Aware Updating on the cluster.")
	}
	return nil
}

// checkClusterMove is section 7 for a move of a role, after checkPair's own checks, in the same transaction.
func (s *Service) checkClusterMove(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID, chk *winmod.OperationCheck) error {
	h := hostsOf(req, peer)
	vm := strings.ToLower(str(req.Params, "vmId"))
	src, err := readFresh[cluster.Status](ctx, tx, h.source, cluster.StatusAction, "")
	if err != nil {
		return err
	}
	dst, err := readFresh[cluster.Status](ctx, tx, h.dest, cluster.StatusAction, "")
	if err != nil {
		return err
	}
	if src == nil || dst == nil {
		return clusterStateUnknown()
	}
	if err := clusterFacts(src, dst, str(req.Params, "groupId"), vm, str(req.Params, "type")); err != nil {
		return err
	}
	opID, err := uuid.Parse(str(req.Params, "opId"))
	if err != nil {
		return apperr.Invalid("params.opId", "Send the operation's ID.")
	}
	pairID, err := uuid.Parse(str(req.Params, winmod.ParamPairOpID))
	if err != nil {
		return apperr.Invalid("params.pairOpId", "Send the ID of the move's other half.")
	}
	if err := requireNoOpenOnVM(ctx, tx, req.Device.Org, vm, opID, pairID); err != nil {
		return err
	}
	// The encryption of a cluster's migration traffic has not been proven on a cluster (S12), so an organization that refuses
	// unencrypted traffic gets no cluster move (section 2.5: without the proof, the setting off means no migration).
	allowed, err := s.allowsUnencrypted(ctx, tx, req.Device.Org)
	if err != nil {
		return err
	}
	if !allowed {
		return apperr.Conflict(CodeUnencryptedMigration, "This organization refuses unencrypted migration traffic, and EasyRMM cannot yet show that a cluster's migration is encrypted. Allow unencrypted traffic in the organization's settings to move clustered virtual machines, or move them with the cluster's own tools.")
	}
	if err := checkSessions(ctx, tx, h.source, vm); err != nil {
		return err
	}
	rep, err := readReplicaHost(ctx, tx, h.source)
	if err != nil {
		return err
	}
	if seen := rep.seen(vm); seen.Known && seen.Mode != "none" {
		return apperr.Conflict(CodeReplicationEnabled, "This virtual machine is replicated. It is not moved while it is replicated.")
	}
	if err := s.RequireTPMOpenable(ctx, tx, TPMCheck{Source: h.source, Destination: h.dest, VMID: vm, Code: CodeTPMDestinationCannotOpen}); err != nil {
		return err
	}
	if req.Action.Pair.Role == winmod.PairSend {
		switches, err := receivedSwitches(ctx, tx, pairID)
		if err != nil {
			return err
		}
		if chk.Inject == nil {
			chk.Inject = map[string]any{}
		}
		chk.Inject[cluster.ParamNode] = dst.LocalNode
		chk.Inject[cluster.ParamReceive] = map[string]any{"switches": switches}
	}
	if d, ok := chk.Data.(*opData); ok && d.peer != nil {
		d.peer.audit["cluster"] = src.Name
		d.peer.audit["node"] = dst.LocalNode
		d.peer.audit["type"] = str(req.Params, "type")
		d.peer.audit["warning"] = MigrationEncryptionWarning
	}
	return nil
}

// receivedSwitches are the names of the virtual switches the receive recorded on its node.
func receivedSwitches(ctx context.Context, tx pgx.Tx, id uuid.UUID) ([]string, error) {
	var outputs []byte
	if err := tx.QueryRow(ctx, `SELECT outputs FROM hyperv_operations WHERE id = $1`, id).Scan(&outputs); err != nil {
		return nil, err
	}
	var outs []struct {
		Kind  string `json:"kind"`
		Value string `json:"value"`
	}
	if json.Unmarshal(outputs, &outs) != nil {
		return nil, apperr.Conflict(CodeReceiveNotReady, "The other node has not recorded its switches yet. Wait a minute and try again. Nothing was started.")
	}
	names := []string{}
	for _, o := range outs {
		if o.Kind == "switch" {
			names = append(names, o.Value)
		}
	}
	return names, nil
}

// checkClusterStorage is the gate of cluster_vm_move_storage: an operation on the owner node, with no other one open on the virtual
// machine anywhere. The node checks the role, the volume and the space itself.
func (s *Service) checkClusterStorage(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	chk, err := s.checkStart(ctx, tx, req)
	if err != nil {
		return chk, err
	}
	d, ok := chk.Data.(*opData)
	if !ok {
		return chk, errors.New("hyperv: an operation without its check")
	}
	return chk, requireNoOpenOnVM(ctx, tx, req.Device.Org, str(req.Params, "vmId"), d.opID)
}

// checkRoleStart refuses to start a role while an operation is open on its virtual machine: a move under way brings it online itself.
func (s *Service) checkRoleStart(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	if err := lockHost(ctx, tx, req.Device.ID); err != nil {
		return winmod.OperationCheck{}, err
	}
	return winmod.OperationCheck{}, requireNoOpenOnVM(ctx, tx, req.Device.Org, str(req.Params, "vmId"))
}
