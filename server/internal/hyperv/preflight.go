package hyperv

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
)

// clusteredHostRefused are the actions that wave 1 and 2 refuse on a failover cluster node (plan section 5.9): a change
// there would have to be made on every node. The wave-3 cluster package replaces this rule for what it manages.
var clusteredHostRefused = []string{"hyperv.service_restart"}

// clusteredHostSwitch says a switch rename, removal or external change.
func clusteredHostSwitch(action string) bool {
	return strings.HasPrefix(action, "hyperv.switch_") && (strings.Contains(action, "rename") || strings.Contains(action, "remove") || strings.Contains(action, "external"))
}

// hostWide says an operation of this kind works on the whole host, not on one VM: it conflicts with any open operation
// of the host, and any operation conflicts with it.
func hostWide(kind string) bool { return strings.HasPrefix(kind, "host") }

// preflight is the server's check before any change (plan section 1b.6). Every refusal is a 409 with a stable code and
// plain words, and nothing exists yet: no job, no record.
func (s *Service) preflight(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, opID uuid.UUID) error {
	a, dev := req.Action, req.Device
	if err := s.requireOnline(ctx, tx, dev.ID, "host_offline"); err != nil {
		return err
	}
	if err := s.requireAgent(ctx, tx, dev.ID); err != nil {
		return err
	}
	// The patching agent has to wait for the operation, or the person has to say it will not.
	if s.patch != nil {
		linked, holds, err := s.patch.HoldCapability(ctx, dev.ID)
		if err != nil {
			return err
		}
		if linked && !holds && !a.NoHold {
			if a.NeedsStepUp() {
				return apperr.Conflict("easypatch_agent_too_old", "The EasyPatch agent on this host does not wait for Hyper-V operations, and this change is too risky to start without it. Update the EasyPatch agent first.")
			}
			if !slices.Contains(req.Acks, AckEasyPatch) {
				return apperr.Conflict("easypatch_confirm", "The EasyPatch agent on this host will not wait for this operation. Confirm that, or update the agent first.")
			}
		}
	}
	if err := s.restartPending(ctx, tx, dev.ID); err != nil {
		return err
	}
	if err := s.noOpenOperation(ctx, tx, req, opID); err != nil {
		return err
	}
	return s.clusterRules(ctx, tx, req)
}

// requireOnline refuses a computer whose agent has not been heard within two minutes.
func (s *Service) requireOnline(ctx context.Context, tx pgx.Tx, device uuid.UUID, code string) error {
	var seen *time.Time
	if err := tx.QueryRow(ctx, `SELECT agent_last_seen_at FROM devices WHERE id = $1`, device).Scan(&seen); err != nil {
		return err
	}
	if seen == nil || s.now().Sub(*seen) > OnlineWithin {
		return apperr.Conflict(code, "The Hyper-V host is not answering. Wait until it is online, then try again. Nothing was started.")
	}
	return nil
}

// requireAgent refuses an agent older than the first one that carries the host side of the failure safety.
func (s *Service) requireAgent(ctx context.Context, tx pgx.Tx, device uuid.UUID) error {
	var version *string
	if err := tx.QueryRow(ctx, `SELECT agent_version FROM devices WHERE id = $1`, device).Scan(&version); err != nil {
		return err
	}
	if version == nil || !versionAtLeast(*version, MinAgentVersion) {
		return apperr.Conflict("agent_too_old", "The EasyRMM agent on the Hyper-V host is too old for this. Update it, then try again. Nothing was started.")
	}
	return nil
}

// versionAtLeast compares versions like 1.0.0-rc.20. A version that does not parse is too old.
func versionAtLeast(have, min string) bool {
	h, okH := parseVersion(have)
	m, okM := parseVersion(min)
	if !okH || !okM {
		return false
	}
	for i := range 3 {
		if h.core[i] != m.core[i] {
			return h.core[i] > m.core[i]
		}
	}
	switch {
	case len(h.pre) == 0:
		return true
	case len(m.pre) == 0:
		return false
	}
	for i := 0; i < len(h.pre) && i < len(m.pre); i++ {
		hn, hErr := strconv.Atoi(h.pre[i])
		mn, mErr := strconv.Atoi(m.pre[i])
		switch {
		case hErr == nil && mErr == nil && hn != mn:
			return hn > mn
		case hErr == nil && mErr != nil:
			return false
		case hErr != nil && mErr == nil:
			return true
		case hErr != nil && mErr != nil && h.pre[i] != m.pre[i]:
			return h.pre[i] > m.pre[i]
		}
	}
	return len(h.pre) >= len(m.pre)
}

type version struct {
	core [3]int
	pre  []string
}

func parseVersion(v string) (version, bool) {
	v = strings.TrimPrefix(strings.TrimSpace(v), "v")
	core, pre, _ := strings.Cut(v, "-")
	pre, _, _ = strings.Cut(pre, "+")
	core, _, _ = strings.Cut(core, "+")
	parts := strings.Split(core, ".")
	if len(parts) != 3 {
		return version{}, false
	}
	var out version
	for i, p := range parts {
		n, err := strconv.Atoi(p)
		if err != nil || n < 0 {
			return version{}, false
		}
		out.core[i] = n
	}
	if pre != "" {
		out.pre = strings.Split(pre, ".")
	}
	return out, true
}

// restartPending refuses an operation while a restart or shutdown is counting down (contract section 5.2): a run that
// is sent or running, or succeeded in the last ten minutes; the device expected offline; or an EasyPatch restart.
func (s *Service) restartPending(ctx context.Context, tx pgx.Tx, device uuid.UUID) error {
	var pending bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM job_runs r JOIN jobs j ON j.id = r.job_id
			WHERE r.device_id = $1 AND j.hv_held AND j.kind <> 'software'
			  AND (r.status IN ('sent', 'running') OR (r.status = 'succeeded' AND r.finished_at > $2::timestamptz)))
		OR EXISTS (SELECT 1 FROM device_expected_offline e WHERE e.device_id = $1 AND e.until_at > $3::timestamptz)`,
		device, s.now().Add(-RestartRecently), s.now()).Scan(&pending)
	if err != nil {
		return err
	}
	if !pending && s.patch != nil {
		if pending, err = s.patch.RestartActive(ctx, device); err != nil {
			return err
		}
	}
	if pending {
		return apperr.Conflict("restart_pending", "A restart or shutdown of this host is counting down or has just run. Wait ten minutes, then try again. Nothing was started.")
	}
	return nil
}

// noOpenOperation refuses a second open operation on the same VM, or on the host for a host-wide one. A send does not count its own receive
// (pairExempt; the same check binds it to that receive).
func (s *Service) noOpenOperation(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, opID uuid.UUID) error {
	dev := req.Device
	vm := str(req.Params, "vmId")
	var busy bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations o
		WHERE o.settled_at IS NULL AND o.id <> $1 AND o.id <> $5 AND (o.device_id = $2 OR $2 = ANY (o.peer_device_ids))
		  AND ($3::boolean OR left(o.kind, 4) = 'host' OR ($4::text <> '' AND o.vm_id = $4::text)))`,
		opID, dev.ID, hostWide(req.Action.Operation), vm, pairExempt(req)).Scan(&busy)
	if err != nil {
		return err
	}
	if busy {
		return apperr.Conflict("vm_operation_open", "Another Hyper-V operation is still open on this virtual machine (or this host). Finish, resume or close it first.")
	}
	return nil
}

// clusterRules are the cluster conflicts of waves 1 and 2: a change to a clustered VM, and the host-wide changes a
// cluster node refuses. Both read the last snapshots the server took; a missing or old snapshot is not a refusal, the
// script checks again on the computer.
func (s *Service) clusterRules(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) error {
	dev := req.Device
	if id := strings.ToLower(str(req.Params, "vmId")); id != "" && !isClusterChange(req.Action.Name) && !network.ClusterNicOnly(req.Action.Name, req.Params) {
		var data []byte
		var taken time.Time
		if err := tx.QueryRow(ctx, `SELECT data, taken_at FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.inventory' AND params_hash = ''`, dev.ID).Scan(&data, &taken); err == nil &&
			s.now().Sub(taken) <= PeerInventoryMaxAge {
			var inv struct {
				VMs []struct {
					ID        string `json:"id"`
					Clustered bool   `json:"clustered"`
				} `json:"vms"`
			}
			if json.Unmarshal(data, &inv) == nil {
				for _, v := range inv.VMs {
					if strings.EqualFold(v.ID, id) && v.Clustered {
						return apperr.Conflict("clustered_vm", "This virtual machine is a cluster role. Manage it from the cluster. Nothing was started.")
					}
				}
			}
		}
	}
	if slices.Contains(clusteredHostRefused, req.Action.Name) || clusteredHostSwitch(req.Action.Name) {
		var data []byte
		if err := tx.QueryRow(ctx, `SELECT data FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.status' AND params_hash = ''`, dev.ID).Scan(&data); err == nil {
			var st struct {
				Cluster struct {
					Node bool `json:"node"`
				} `json:"cluster"`
			}
			if json.Unmarshal(data, &st) == nil && st.Cluster.Node {
				if clusteredHostSwitch(req.Action.Name) {
					return apperr.Conflict("clustered_host", "This computer is a cluster node, where a switch must have the same name on every node, so EasyRMM does not change it there. Change it with Hyper-V Manager on each node. Nothing was started.")
				}
				return apperr.Conflict("clustered_host", "This host is a failover cluster node. Make this change from the cluster, on every node. Nothing was started.")
			}
		}
	}
	return nil
}

// registeredPrefixLen is how many leading hex characters of a VM ID the server sends. The 16 KiB bound on a job's parameters
// (agentproto.MaxParamsBytes) holds about 400 full IDs; eight characters hold about 1,600. The host keeps a file when its
// name starts with a listed prefix, so a collision (about one in 2^32 for each pair) only keeps a file that was free to delete.
// It can never delete one that a VM uses (contract section 4, "_registeredVmIds").
const registeredPrefixLen = 8

// paramsSlack is room kept for the other server-only parameters (_reserved, _hold) when the list is measured.
const paramsSlack = 1024

// compactRegistered is the sorted, de-duplicated set of the IDs' first eight hex characters, joined without separators.
func compactRegistered(ids []string) string {
	set := make([]string, 0, len(ids))
	for _, id := range ids {
		id = strings.ToLower(strings.ReplaceAll(strings.Trim(id, "{}"), "-", ""))
		if len(id) >= registeredPrefixLen && strings.Trim(id[:registeredPrefixLen], "0123456789abcdef") == "" {
			set = append(set, id[:registeredPrefixLen])
		}
	}
	slices.Sort(set)
	return strings.Join(slices.Compact(set), "")
}

// injectRegistered adds _registeredVmIds: the VM IDs of every Hyper-V host of the organization, from their latest
// inventories. An action that deletes is refused when any host's inventory is older than a day or cut
// (peer_inventory_stale); the read that lists leftovers is sent anyway, and the console shows the same sentence.
func (s *Service) injectRegistered(ctx context.Context, req winmod.OperationRequest, inject map[string]any) error {
	ids, stale, unread, err := s.registeredVMs(ctx, req.Device.Org)
	if err != nil {
		return err
	}
	// A delete waits for these hosts: the server reads them itself, and the operator only waits.
	s.wantRead(unread...)
	deleting := !req.Action.IsPlainRead() && req.Action.Name != "hyperv.leftovers_list"
	if deleting && req.Action.Name == "hyperv.leftovers_delete" {
		// A pair's leftovers wait until both hosts were read after both halves settled (ADR-0115 section 1.5).
		more, err := s.pairLeftoversStale(ctx, str(req.Params, "items"))
		if err != nil {
			return err
		}
		stale = append(stale, more...)
	}
	if len(stale) > 0 && deleting {
		return apperr.Conflict("peer_inventory_stale", "Cannot be sure: "+strings.Join(stale, "; ")+". Nothing was deleted.")
	}
	var waiting string
	if req.Action.Name == "hyperv.leftovers_list" {
		// The list says of each item what the delete would say, so that the two agree.
		ops, err := s.pairWaiting(ctx, req.Device.ID)
		if err != nil {
			return err
		}
		waiting = strings.Join(ops, ",")
		if len(stale) > 0 {
			waiting = "*"
		}
	}
	compact := compactRegistered(ids)
	own, _ := json.Marshal(req.Params)
	if len(own)+len(compact)+len(waiting)+paramsSlack > agentproto.MaxParamsBytes {
		return apperr.Conflict("vm_list_too_large", "This organization has too many virtual machines for the server to send the list. Nothing was deleted.")
	}
	inject[winmod.ParamRegisteredIDs] = compact
	if waiting != "" {
		inject[winmod.ParamUnreadOps] = waiting
	}
	return nil
}

// registeredVMs reads the union of VM IDs from the latest inventory of every Hyper-V host of the organization (and of its move records of
// the last 30 days), and says,
// for each host whose inventory is missing, old or cut, why it cannot be sure.
func (s *Service) registeredVMs(ctx context.Context, org uuid.UUID) (ids, stale []string, unread []uuid.UUID, err error) {
	set := map[string]bool{}
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.id, d.name, s.taken_at, s.data FROM devices d
			LEFT JOIN windows_module_snapshots s ON s.device_id = d.id AND s.action = 'hyperv.inventory' AND s.params_hash = ''
			WHERE d.organization_id = $1 AND d.platform = 'windows' AND d.agent_public_key IS NOT NULL AND d.replaced_at IS NULL
			  AND (s.device_id IS NOT NULL OR EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.roles, '[]'::jsonb)) r
				WHERE r->>'name' = $2::text AND r->>'state' IN ('present', 'passive')))
			ORDER BY d.name`, org, agentproto.RoleHyperV)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			var name string
			var taken *time.Time
			var data []byte
			if err := rows.Scan(&id, &name, &taken, &data); err != nil {
				return err
			}
			switch {
			case taken == nil:
				stale = append(stale, name+" has not been read")
				unread = append(unread, id)
				continue
			case s.now().Sub(*taken) > PeerInventoryMaxAge:
				stale = append(stale, fmt.Sprintf("%s not read since %s", name, taken.UTC().Format("2006-01-02 15:04 UTC")))
				unread = append(unread, id)
				continue
			}
			var inv struct {
				Truncated bool `json:"truncated"`
				VMs       []struct {
					ID string `json:"id"`
				} `json:"vms"`
			}
			if err := json.Unmarshal(data, &inv); err != nil {
				stale = append(stale, name+" could not be read")
				continue
			}
			if inv.Truncated {
				stale = append(stale, name+" has more virtual machines than its list holds")
			}
			for _, v := range inv.VMs {
				set[strings.ToLower(strings.Trim(v.ID, "{}"))] = true
			}
		}
		return rows.Err()
	})
	if err != nil {
		return nil, nil, nil, err
	}
	// The VMs of the organization's moves, exports, imports and Replica records of the last 30 days stay listed while the inventories catch
	// up (ADR-0115 section 1.5): right after a move, neither host's inventory may list the VM.
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		moved, err := recentMoveIDs(ctx, tx, org)
		for _, id := range moved {
			set[id] = true
		}
		return err
	}); err != nil {
		return nil, nil, nil, err
	}
	ids = make([]string, 0, len(set))
	for id := range set {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	return ids, stale, unread, nil
}
