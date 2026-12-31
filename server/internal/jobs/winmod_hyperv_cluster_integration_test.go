//go:build integration

package jobs

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
)

// The moves of a clustered virtual machine (ADR-0115 section 7, W3-8b) through the real catalog, the real gate and a real PostgreSQL.
// A (HQ) is the node that owns the role, B (Branch) the target node.

const (
	clGroup = "a1a1a1a1-0000-4000-8000-000000000001"
	clPath  = `C:\ClusterStorage\Volume1\guest-1`
)

// clusterRead is a node's cluster_status: its own name, the other node, the updating run and the role's owner.
func (p *pairFixture) clusterRead(dev uuid.UUID, local, cluster, peerState, cau, owner string) {
	p.read(dev, "hyperv.cluster_status", `{}`, fmt.Sprintf(`{"state":"ok","localNode":%q,"name":%q,"id":"c0000000-0000-4000-8000-000000000001","nodes":[{"name":"HV-A","state":"up"},{"name":"HV-B","state":%q}],"volumes":[],"roles":[{"groupId":%q,"vmId":%q,"name":"guest-1","ownerNode":%q,"state":"online"}],"cauRunning":%s,"truncated":false}`,
		local, cluster, peerState, clGroup, vmA, owner, cau), 10*time.Second)
}

func (p *pairFixture) clusterReads(peerState, cau, owner string) {
	p.clusterRead(p.a, "HV-A", "CL1", peerState, cau, owner)
	p.clusterRead(p.b, "HV-B", "CL1", peerState, cau, owner)
}

// encrypts marks a node's read of the cluster as one that sends memory over SMB and requires SMB encryption.
func (p *pairFixture) encrypts(dev uuid.UUID) {
	p.exec(`UPDATE windows_module_snapshots SET data = data || '{"migrationPerformance":"smb","smbEncryption":true}' WHERE device_id = $1 AND action = 'hyperv.cluster_status'`, dev)
}

func (p *pairFixture) clusterHalf(who access.Caller, dev uuid.UUID, action string, op, pair, peer uuid.UUID) (*WinmodRun, error) {
	params := map[string]any{"opId": op.String(), "groupId": clGroup, "vmId": vmA, "vmName": "guest-1", "type": "live", "pairOpId": pair.String(), "peerDeviceId": peer.String()}
	return p.svc.RunWinmod(p.ctx, who, WinmodInput{DeviceID: dev, Action: action, Params: []byte(jsonOf(params)), Confirm: action + ":guest-1"})
}

func (p *pairFixture) clusterReceive(who access.Caller, recv, send uuid.UUID) (*WinmodRun, error) {
	return p.clusterHalf(who, p.b, "hyperv.cluster_vm_receive", recv, send, p.a)
}

func (p *pairFixture) clusterSend(who access.Caller, send, recv uuid.UUID) (*WinmodRun, error) {
	return p.clusterHalf(who, p.a, "hyperv.cluster_vm_move", send, recv, p.b)
}

// clusteredInventory is A's inventory with the virtual machine marked as a cluster role: every other change to it is refused.
func (p *pairFixture) clusteredInventory(dev uuid.UUID, listed bool) {
	p.t.Helper()
	vms := ""
	if listed {
		vms = fmt.Sprintf(`{"id":%q,"name":"guest-1","state":"running","clustered":true}`, vmA)
	}
	p.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.inventory'`, dev)
	p.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), false, $2)`,
		dev, fmt.Sprintf(`{"total":1,"truncated":false,"vms":[%s]}`, vms))
}

func clusterFixture(t *testing.T) *pairFixture {
	p := pairFixtureNew(t)
	p.exec(`UPDATE organizations SET hyperv_allow_unencrypted_replica = true WHERE id = $1`, p.acme)
	p.clusteredInventory(p.a, true)
	p.read(p.a, "hyperv.vm_tpm_status", fmt.Sprintf(`{"vmId":%q}`, vmA), tpmStatus(false, false), time.Minute)
	return p
}

func TestHyperVClusterMoveGate(t *testing.T) {
	p := clusterFixture(t)
	recv, send := uuid.New(), uuid.New()

	refused := func(what, code string) {
		t.Helper()
		_, err := p.clusterReceive(p.admin, recv, send)
		refusedWith(t, what, err, code)
	}
	refused("no cluster reads", hyperv.CodeClusterStateUnknown)
	p.clusterReads("up", "false", "HV-A")
	p.clusterRead(p.b, "HV-B", "CL2", "up", "false", "HV-A")
	refused("another cluster", hyperv.CodeNotSameCluster)
	p.clusterReads("paused", "false", "HV-A")
	refused("paused node", hyperv.CodeNodeNotUp)
	p.clusterReads("up", "false", "HV-B")
	refused("not the owner", hyperv.CodeRoleNotHere)
	p.clusterReads("up", "true", "HV-A")
	refused("updating run", hyperv.CodeCAURunning)
	p.clusterReads("up", "null", "HV-A")
	refused("updating run unknown", hyperv.CodeCAUUnknown)
	p.clusterReads("up", "false", "HV-A")

	p.exec(`UPDATE organizations SET hyperv_allow_unencrypted_replica = false WHERE id = $1`, p.acme)
	refused("unencrypted refused", hyperv.CodeUnencryptedMigration)
	// With the setting off, both nodes must say they encrypt: one that does not say is refused too.
	p.encrypts(p.a)
	refused("only one node encrypts", hyperv.CodeUnencryptedMigration)
	p.exec(`UPDATE organizations SET hyperv_allow_unencrypted_replica = true WHERE id = $1`, p.acme)

	if n := p.count(`SELECT count(*) FROM hyperv_operations`); n != 0 {
		t.Fatalf("%d records after refusals", n)
	}

	// Permissions: a technician may not move, and the site administrator of A's site has nothing at B's.
	if _, err := p.clusterReceive(p.tech, recv, send); err == nil {
		t.Fatal("a technician started a move")
	}
	if _, err := p.clusterReceive(p.siteAdmin, recv, send); err == nil {
		t.Fatal("the other node's site needs the permission too")
	}
	run, err := p.clusterReceive(p.admin, recv, send)
	if err != nil {
		t.Fatal(err)
	}
	if got := p.jobParams(run.JobID); got["_node"] != nil || got["_receive"] != nil {
		t.Errorf("the receive was told a node: %v", got)
	}
	p.started(p.b, run, recv)

	// The move waits for the receive, then gets the target node's name as that node said it, and its switches.
	entry := pairEntry(recv, "cluster_receive", "running", atAwait)
	entry = entry[:len(entry)-1] + `,"outputs":[{"index":0,"kind":"switch","value":"LAN","step":1,"state":"exists","leftoverCandidate":false},{"index":1,"kind":"external_switch","value":"LAN","step":1,"state":"exists","leftoverCandidate":false}]}`
	p.status(p.b, "["+entry+"]", `[]`, 0)
	// A node without an agent is never the target of a move.
	p.exec(`UPDATE devices SET agent_version = NULL WHERE id = $1`, p.b)
	_, err = p.clusterSend(p.admin, send, recv)
	refusedWith(t, "not enrolled", err, hyperv.CodeNodeNotEnrolled)
	p.setVersion(p.b, hvAgent)
	// The organization now refuses unencrypted traffic and both nodes encrypt: the move goes, and the node is told to check itself.
	p.exec(`UPDATE organizations SET hyperv_allow_unencrypted_replica = false WHERE id = $1`, p.acme)
	p.encrypts(p.a)
	p.encrypts(p.b)
	srun, err := p.clusterSend(p.admin, send, recv)
	if err != nil {
		t.Fatal(err)
	}
	sp := p.jobParams(srun.JobID)
	r, _ := sp["_receive"].(map[string]any)
	sw, _ := r["switches"].([]any)
	ext, _ := r["externalSwitches"].([]any)
	if sp["_node"] != "HV-B" || len(sw) != 1 || sw[0] != "LAN" || len(ext) != 1 || ext[0] != "LAN" || sp["_requireEncryption"] != true {
		t.Fatalf("the move's injected params: %v %v", sp["_node"], sp["_receive"])
	}
	for _, op := range []uuid.UUID{recv, send} {
		if p.audited("hyperv.operation_recorded", op, p.a) == 0 || p.audited("hyperv.operation_recorded", op, p.b) == 0 {
			t.Errorf("%s is not audited on both nodes", op)
		}
	}

	// While it is open no other operation starts on the virtual machine, and its role is not started.
	_, err = p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.b, Action: "hyperv.cluster_role_start", Params: []byte(jsonOf(map[string]any{"groupId": clGroup, "vmId": vmA}))})
	refusedWith(t, "start during a move", err, "vm_operation_open")

	// The move fails and the role stayed: the fresh reads of both nodes say so, and the waiting node is released.
	p.started(p.a, srun, send)
	failed := pairEntry(send, "cluster_move", "failed", moving)
	p.status(p.a, "["+failed+"]", `[]`, 0)
	p.clusteredInventory(p.a, true)
	p.inventory(p.b, "0 seconds", false, false)
	if err := p.hv.Tick(p.ctx); err != nil {
		t.Fatal(err)
	}
	if v := p.detail(send, "moveVerdict"); v != hyperv.VerdictNotMoved {
		t.Fatalf("the verdict: %q (send %s)", v, p.state(send))
	}
	if p.jobsOf(p.b, "hyperv.op_pair_end") != 1 {
		t.Error("the receive was not released")
	}
}

// Every other change to a clustered virtual machine stays refused; its storage move and its start are the cluster's own.
func TestHyperVClusterStorageAndStart(t *testing.T) {
	p := clusterFixture(t)
	storage := func(who access.Caller, op uuid.UUID) (*WinmodRun, error) {
		params := map[string]any{"opId": op.String(), "groupId": clGroup, "vmId": vmA, "vmName": "guest-1", "path": clPath, "sizeMb": 1024}
		return p.svc.RunWinmod(p.ctx, who, WinmodInput{DeviceID: p.a, Action: "hyperv.cluster_vm_move_storage", Params: []byte(jsonOf(params)), Confirm: "hyperv.cluster_vm_move_storage:guest-1"})
	}
	if _, err := storage(p.tech, uuid.New()); err == nil {
		t.Fatal("a technician moved storage")
	}
	op := uuid.New()
	if _, err := storage(p.admin, op); err != nil {
		t.Fatal(err)
	}
	if got := p.str(`SELECT kind FROM hyperv_operations WHERE id = $1`, op); got != "storage_move" {
		t.Errorf("kind: %s", got)
	}
	_, err := storage(p.admin, uuid.New())
	refusedWith(t, "a second move", err, "vm_operation_open")
	start := WinmodInput{DeviceID: p.b, Action: "hyperv.cluster_role_start", Params: []byte(jsonOf(map[string]any{"groupId": clGroup, "vmId": vmA}))}
	_, err = p.svc.RunWinmod(p.ctx, p.admin, start)
	refusedWith(t, "start while the storage moves", err, "vm_operation_open")
	p.exec(`UPDATE hyperv_operations SET settled_at = now(), state = 'succeeded' WHERE id = $1`, op)
	if _, err := p.svc.RunWinmod(p.ctx, p.tech, start); err != nil {
		t.Fatalf("a technician starts a role: %v", err)
	}
	// Of a clustered machine's adapter only "protected network" and the switch are changed.
	nic := func(extra map[string]any) error {
		params := map[string]any{"vmId": vmA, "vmName": "guest-1", "adapterId": clGroup, "clusterMonitored": false}
		for k, v := range extra {
			params[k] = v
		}
		_, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.a, Action: "hyperv.vm_nic_set", Params: []byte(jsonOf(params)), Confirm: "hyperv.vm_nic_set:guest-1"})
		return err
	}
	refusedWith(t, "another adapter setting with it", nic(map[string]any{"dhcpGuard": true}), "clustered_vm")
	if err := nic(nil); err != nil {
		t.Fatalf("protected network of a clustered machine: %v", err)
	}
}

// A clustered machine's switch is changed only when every node of the cluster has a switch of that name, by its own recent reads; and
// its role is stopped only while no operation is open on it (ADR-0115 section 7).
func TestHyperVClusterSwitchAndStop(t *testing.T) {
	p := clusterFixture(t)
	p.clusterReads("up", "false", "HV-A")
	const swID = "b2b2b2b2-0000-4000-8000-000000000001"
	switches := func(dev uuid.UUID, names ...string) {
		rows := make([]string, len(names))
		for i, n := range names {
			rows[i] = fmt.Sprintf(`{"id":"b2b2b2b2-0000-4000-8000-%012d","name":%q,"type":"internal","boundAdapter":"","allowManagementOS":false,"vmCount":0,"notes":"","embeddedTeaming":false}`, i+1, n)
		}
		p.read(dev, "hyperv.switch_list", `{}`, `{"switches":[`+strings.Join(rows, ",")+`],"adapters":[],"clusterNode":true}`, 10*time.Second)
	}
	nic := func(extra map[string]any) (*WinmodRun, error) {
		params := map[string]any{"vmId": vmA, "vmName": "guest-1", "adapterId": clGroup, "switchId": swID}
		for k, v := range extra {
			params[k] = v
		}
		return p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.a, Action: "hyperv.vm_nic_set", Params: []byte(jsonOf(params)), Confirm: "hyperv.vm_nic_set:guest-1"})
	}
	refused := func(what, code string) *apperr.Error {
		t.Helper()
		_, err := nic(nil)
		refusedWith(t, what, err, code)
		e, _ := apperr.As(err)
		return e
	}
	_ = refused("no switch read of this node", hyperv.CodeSwitchStateUnknown)
	switches(p.a, "p2-nowhere")
	if e := refused("the other node not read", hyperv.CodeSwitchStateUnknown); e.Fields["nodes"] != "HV-B" {
		t.Errorf("unread nodes: %v", e.Fields)
	}
	switches(p.b, "LAN")
	if e := refused("a name the other node lacks", hyperv.CodeSwitchMissingOnNode); e.Fields["nodes"] != "HV-B" || !strings.Contains(e.Message, "p2-nowhere") {
		t.Errorf("missing: %v %q", e.Fields, e.Message)
	}
	// A computer whose read is of another cluster is not this cluster's node.
	switches(p.b, "p2-nowhere")
	p.clusterRead(p.b, "HV-B", "CL2", "up", "false", "HV-A")
	_ = refused("another cluster's node", hyperv.CodeSwitchStateUnknown)
	p.clusterReads("up", "false", "HV-B")
	_ = refused("not the owner", hyperv.CodeRoleNotHere)
	p.clusterReads("up", "false", "HV-A")
	// What the caller says about the check is not taken.
	if _, err := nic(map[string]any{"_clusterSwitch": "x"}); err == nil {
		t.Fatal("the caller sent the checked name")
	}
	run, err := nic(nil)
	if err != nil {
		t.Fatal(err)
	}
	if got := p.jobParams(run.JobID)["_clusterSwitch"]; got != "p2-nowhere" {
		t.Errorf("injected: %v", got)
	}
	// A stale inventory's clustered mark without a read of the cluster refuses.
	p.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.cluster_status'`, p.a)
	_ = refused("no cluster read", hyperv.CodeSwitchStateUnknown)

	stop := func(who access.Caller, action string, extra map[string]any) error {
		params := map[string]any{"groupId": clGroup, "vmId": vmA, "vmName": "guest-1"}
		for k, v := range extra {
			params[k] = v
		}
		_, err := p.svc.RunWinmod(p.ctx, who, WinmodInput{DeviceID: p.a, Action: action, Params: []byte(jsonOf(params)), Confirm: action + ":guest-1"})
		return err
	}
	if err := stop(p.tech, "hyperv.cluster_role_stop", map[string]any{"how": "save"}); err != nil {
		t.Fatalf("a technician stops a role: %v", err)
	}
	if err := stop(p.admin, "hyperv.cluster_role_turn_off", nil); err != nil {
		t.Fatalf("turn off: %v", err)
	}
	p.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), false, '{}')
		ON CONFLICT DO NOTHING`, p.b)
	params := map[string]any{"opId": uuid.NewString(), "groupId": clGroup, "vmId": vmA, "vmName": "guest-1", "path": clPath, "sizeMb": 1024}
	if _, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.a, Action: "hyperv.cluster_vm_move_storage", Params: []byte(jsonOf(params)), Confirm: "hyperv.cluster_vm_move_storage:guest-1"}); err != nil {
		t.Fatal(err)
	}
	refusedWith(t, "stop during a storage move", stop(p.admin, "hyperv.cluster_role_stop", map[string]any{"how": "shutdown"}), "vm_operation_open")
	refusedWith(t, "turn off during a storage move", stop(p.admin, "hyperv.cluster_role_turn_off", nil), "vm_operation_open")
}
