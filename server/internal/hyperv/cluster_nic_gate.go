package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/cluster"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
)

// The switch of a clustered virtual machine's adapter (ADR-0115 section 7). The machine can fail over to any node, so the
// switch must be on every node under the same name. The server says so from each node's own recent reads (cluster_status, which
// says which node a computer is, and switch_list), as the TPM check reads both hosts; a name in the request decides nothing.
// The script changes a clustered machine's switch only to the name injected here.

const (
	CodeSwitchMissingOnNode = "switch_missing_on_node"
	CodeSwitchStateUnknown  = "cluster_switches_unknown"

	// paramClusterSwitch is the switch's name once every node was found to have it.
	paramClusterSwitch = "_clusterSwitch"
)

// switchListAction is the read of a host's switches.
const switchListAction = "hyperv.switch_list"

// checkClusterNic is the gate of vm_nic_set. A request that names no switch, or a machine that is not clustered, passes.
func (s *Service) checkClusterNic(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	none := winmod.OperationCheck{}
	switchID, vm := str(req.Params, "switchId"), str(req.Params, "vmId")
	if switchID == "" {
		return none, nil
	}
	own, err := readFresh[cluster.Status](ctx, tx, req.Device.ID, cluster.StatusAction, "")
	if err != nil {
		return none, err
	}
	var role *cluster.Role
	if own != nil && own.State == "ok" {
		for i := range own.Roles {
			if strings.EqualFold(own.Roles[i].VMID, vm) {
				role = &own.Roles[i]
			}
		}
	}
	if role == nil {
		clustered, err := inventoryClustered(ctx, tx, req.Device.ID, vm)
		if err != nil || !clustered {
			return none, err
		}
		return none, apperr.Conflict(CodeSwitchStateUnknown, "The server has no recent read of the cluster from this node, so it cannot check the switch on every node. Keep the dialog open until the nodes are read, and try again. Nothing was changed.")
	}
	if !strings.EqualFold(role.OwnerNode, own.LocalNode) {
		return none, apperr.Conflict(CodeRoleNotHere, "This node does not own the virtual machine's role now. Read the cluster again and start from the node that owns it.")
	}
	if err := lockHost(ctx, tx, req.Device.ID); err != nil {
		return none, err
	}
	if err := requireNoOpenOnVM(ctx, tx, req.Device.Org, vm); err != nil {
		return none, err
	}
	name, found, err := switchName(ctx, tx, req.Device.ID, switchID)
	if err != nil {
		return none, err
	}
	if !found {
		return none, apperr.Conflict(CodeSwitchStateUnknown, "The server has no recent read of this node's virtual switches that lists the chosen one. Keep the dialog open until the nodes are read, and try again. Nothing was changed.")
	}
	var missing, unread []string
	for _, n := range own.Nodes {
		if strings.EqualFold(n.Name, own.LocalNode) {
			continue
		}
		has, read, err := nodeHasSwitch(ctx, tx, req.Device.Org, own, n.Name, name)
		if err != nil {
			return none, err
		}
		switch {
		case !read:
			unread = append(unread, n.Name)
		case !has:
			missing = append(missing, n.Name)
		}
	}
	if len(missing) > 0 {
		e := apperr.Conflict(CodeSwitchMissingOnNode, `These nodes of the cluster have no virtual switch named "`+name+`": `+strings.Join(missing, ", ")+
			". Create it there with the same name, or choose a switch that every node has. Nothing was changed.")
		e.Fields = map[string]string{"nodes": strings.Join(missing, ",")}
		return none, e
	}
	if len(unread) > 0 {
		e := apperr.Conflict(CodeSwitchStateUnknown, "The switches of these nodes of the cluster have not been read in the last few minutes: "+strings.Join(unread, ", ")+
			". Each node needs the EasyRMM agent and must be online. Keep the dialog open until every node is read, and try again. Nothing was changed.")
		e.Fields = map[string]string{"nodes": strings.Join(unread, ",")}
		return none, e
	}
	return winmod.OperationCheck{Inject: map[string]any{paramClusterSwitch: name}}, nil
}

// switchName is the name the host's own recent read gives the switch with this ID.
func switchName(ctx context.Context, tx pgx.Tx, device uuid.UUID, id string) (string, bool, error) {
	list, err := readFresh[network.SwitchList](ctx, tx, device, switchListAction, "")
	if err != nil || list == nil {
		return "", false, err
	}
	for _, sw := range list.Switches {
		if strings.EqualFold(sw.ID, id) {
			return sw.Name, true, nil
		}
	}
	return "", false, nil
}

// nodeHasSwitch looks for the computers of the organization whose own recent read says they are this node of this cluster, and at
// their recent switch reads. read is false when no such computer has both; has is true only when each that has lists the name.
func nodeHasSwitch(ctx context.Context, tx pgx.Tx, org uuid.UUID, own *cluster.Status, node, name string) (has, read bool, err error) {
	rows, err := tx.Query(ctx, `SELECT s.device_id FROM windows_module_snapshots s JOIN devices d ON d.id = s.device_id
		WHERE d.organization_id = $1 AND s.action = $2 AND lower(s.data->>'localNode') = lower($3)`, org, cluster.StatusAction, node)
	if err != nil {
		return false, false, err
	}
	candidates, err := pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
	if err != nil {
		return false, false, err
	}
	has = true
	for _, id := range candidates {
		st, err := readFresh[cluster.Status](ctx, tx, id, cluster.StatusAction, "")
		if err != nil {
			return false, false, err
		}
		// sameCluster also holds the node to the list the owner's read gives.
		if st == nil || !sameCluster(own, st) {
			continue
		}
		list, err := readFresh[network.SwitchList](ctx, tx, id, switchListAction, "")
		if err != nil {
			return false, false, err
		}
		if list == nil {
			continue
		}
		read = true
		if !slices.ContainsFunc(list.Switches, func(sw network.Switch) bool { return sw.Name == name }) {
			has = false
		}
	}
	return read && has, read, nil
}

// inventoryClustered is what the host's stored inventory says of the machine, as the guard of the other changes reads it.
func inventoryClustered(ctx context.Context, tx pgx.Tx, device uuid.UUID, vm string) (bool, error) {
	var data []byte
	err := tx.QueryRow(ctx, `SELECT data FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.inventory'
		AND taken_at > now() - make_interval(secs => $2)`, device, hvlib.InventoryMaxAge.Seconds()).Scan(&data)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	var inv hvlib.Inventory
	if json.Unmarshal(data, &inv) != nil {
		return false, nil //nolint:nilerr // an unreadable snapshot is no evidence: the script checks again on the computer
	}
	return slices.ContainsFunc(inv.VMs, func(v hvlib.InventoryVM) bool { return strings.EqualFold(v.ID, vm) && v.Clustered }), nil
}
