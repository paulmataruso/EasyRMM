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
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The move to another host (ADR-0115 section 3, W3-3b) through the real catalogue (hyperv.vm_migrate_check, vm_migrate_receive and
// vm_migrate), the real gate and a real PostgreSQL: what the server checks of both hosts for both halves, and what it injects. A (HQ) is
// the source, B (Branch) the destination; the fixture's pair framework binds the halves.

const movePath = `D:\VMs`

// read stores a read of the device, taken that long ago, under the params' key, as the server stores a read's result.
func (p *pairFixture) read(dev uuid.UUID, action, params, data string, age time.Duration) {
	p.t.Helper()
	key, err := winmod.ParamsKey([]byte(params))
	if err != nil {
		p.t.Fatal(err)
	}
	p.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = $2 AND params_hash = $3`, dev, action, key)
	p.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', $2, $3, now() - make_interval(secs => $4), false, $5)`,
		dev, action, key, age.Seconds(), data)
}

// hostRead is a host's host_trust_status: its name, its domain, and whether it requires SMB encryption.
func (p *pairFixture) hostRead(dev uuid.UUID, name, domain string, smbEncryption bool) {
	p.read(dev, "hyperv.host_trust_status", `{}`, fmt.Sprintf(`{"domainMember":true,"domainController":false,"domain":%q,"computerName":%q,"computerSid":"S-1-5-21-1-2-3-1001","members":[],"grants":[],"ended":[],"smbInbound":true,"listenerRule":true,"smbEncryption":%t}`,
		domain, name, smbEncryption), time.Minute)
}

// migrationRead is a host's hyperv.status with its migration settings.
func (p *pairFixture) migrationRead(dev uuid.UUID, performance string) {
	p.read(dev, "hyperv.status", `{}`, fmt.Sprintf(`{"serviceState":"running","tools":"present","toolsFeature":"","supported":true,"osBuild":26100,"hypervisorPresent":true,"serverCore":false,"cluster":{"node":false,"name":""},"host":{"logicalProcessors":4,"memoryBytes":1,"memoryFreeBytes":1,"vmPath":"D:\\VMs","vhdPath":"D:\\VMs","numaSpanning":true,"enhancedSession":false,"defaultVersion":"12.0","migration":{"enabled":true,"authentication":"kerberos","performance":%q,"maxMigrations":2,"maxStorageMigrations":2,"networks":[]}},"replicaServer":null,"counts":{},"volumes":[]}`,
		performance), time.Minute)
}

func (p *pairFixture) moveHalf(who access.Caller, dev uuid.UUID, action string, op, pair, peer uuid.UUID, extra map[string]any) (*WinmodRun, error) {
	params := map[string]any{"opId": op.String(), "vmId": vmA, "vmName": "guest-1", "path": movePath, "pairOpId": pair.String(), "peerDeviceId": peer.String()}
	for k, v := range extra {
		params[k] = v
	}
	return p.svc.RunWinmod(p.ctx, who, WinmodInput{DeviceID: dev, Action: action, Params: []byte(jsonOf(params)), Confirm: action + ":guest-1"})
}

func (p *pairFixture) moveReceive(who access.Caller, recv, send uuid.UUID) (*WinmodRun, error) {
	return p.moveHalf(who, p.b, "hyperv.vm_migrate_receive", recv, send, p.a, map[string]any{"sizeMb": 2048, "networks": "a1b2c3d4-0000-4000-8000-000000000001=c065e337-0421-4cb1-bccb-509419d2a771"})
}

func (p *pairFixture) moveSend(who access.Caller, send, recv uuid.UUID) (*WinmodRun, error) {
	return p.moveHalf(who, p.a, "hyperv.vm_migrate", send, recv, p.b, nil)
}

func refusedWith(t *testing.T, what string, err error, code string) {
	t.Helper()
	if err == nil {
		t.Fatalf("%s: accepted", what)
	}
	if got := conflictCode(t, err); got != code {
		t.Fatalf("%s: %s, want %s", what, got, code)
	}
}

func TestHyperVMoveGate(t *testing.T) {
	p := pairFixtureNew(t)
	recv, send := uuid.New(), uuid.New()

	// Without both hosts' own reports of their domain, nothing is started.
	_, err := p.moveReceive(p.admin, recv, send)
	refusedWith(t, "no reads", err, hyperv.CodeMigrationStateUnknown)
	p.hostRead(p.a, "HV-A", "contoso.test", false)
	p.hostRead(p.b, "HV-B", "fabrikam.test", false)
	_, err = p.moveReceive(p.admin, recv, send)
	refusedWith(t, "two domains", err, hyperv.CodeNotSameDomain)
	p.hostRead(p.b, "HV-B", "CONTOSO.test", false)

	// The organization refuses unencrypted traffic (the default): both hosts must use SMB, and B must require SMB encryption.
	_, err = p.moveReceive(p.admin, recv, send)
	refusedWith(t, "no migration reads", err, hyperv.CodeMigrationStateUnknown)
	p.migrationRead(p.a, "tcpip")
	p.migrationRead(p.b, "smb")
	_, err = p.moveReceive(p.admin, recv, send)
	refusedWith(t, "TCP/IP on A", err, hyperv.CodeUnencryptedMigration)
	p.migrationRead(p.a, "smb")
	_, err = p.moveReceive(p.admin, recv, send)
	refusedWith(t, "B does not require encryption", err, hyperv.CodeUnencryptedMigration)
	p.hostRead(p.b, "HV-B", "contoso.test", true)

	// Someone has the VM's console open through A: it would drop at the handover.
	session := uuid.New()
	p.exec(`INSERT INTO hyperv_relay_sessions (id, organization_id, site_id, device_id, vm_id, vm_name, kind, state, operator_id, web_session_id, credential_mode, purpose)
		VALUES ($1, $2, $3, $4, $5, 'guest-1', 'console', 'open', $6, $7, 'typed', 'console')`, session, p.acme, p.hq, p.a, vmA, p.tech.Principal.UserID, uuid.New())
	_, err = p.moveReceive(p.admin, recv, send)
	refusedWith(t, "console open", err, hyperv.CodeVMSessionOpen)
	if e, _ := apperr.As(err); e == nil || e.Message[:16] != "tech@example.com" {
		t.Errorf("the refusal does not name who has the console: %v", err)
	}
	p.exec(`UPDATE hyperv_relay_sessions SET state = 'closed', closed_at = now(), close_reason = 'closed' WHERE id = $1`, session)

	// A replicated VM moves by a planned failover.
	p.read(p.a, "hyperv.replica_status", `{}`, fmt.Sprintf(`{"host":{"fqdn":"HV-A.contoso.test","truncated":false,"vms":[{"id":%q,"name":"guest-1","mode":"primary"}]}}`, vmA), time.Minute)
	_, err = p.moveReceive(p.admin, recv, send)
	refusedWith(t, "replicated", err, hyperv.CodeReplicationEnabled)
	p.read(p.a, "hyperv.replica_status", `{}`, `{"host":{"fqdn":"HV-A.contoso.test","truncated":false,"vms":[]}}`, time.Minute)

	// The vTPM: without a read of it the server cannot tell whether B can open it.
	_, err = p.moveReceive(p.admin, recv, send)
	refusedWith(t, "no TPM read", err, hyperv.CodeTPMStateUnknown)
	p.read(p.a, "hyperv.vm_tpm_status", fmt.Sprintf(`{"vmId":%q}`, vmA), tpmStatus(false, false), time.Minute)
	if n := p.count(`SELECT count(*) FROM hyperv_operations`); n != 0 {
		t.Fatalf("%d records after refusals", n)
	}

	// A technician may not move; the admin may. B is told A's name nowhere, and its own full name as it reported it.
	if _, err := p.moveReceive(p.tech, recv, send); err == nil {
		t.Fatal("a technician started a move")
	}
	run, err := p.moveReceive(p.admin, recv, send)
	if err != nil {
		t.Fatal(err)
	}
	got := p.jobParams(run.JobID)
	if got["_destination"] != "HV-B.contoso.test" || got["_requireEncryption"] != true {
		t.Errorf("receive's injected params: %v %v", got["_destination"], got["_requireEncryption"])
	}
	if _, ok := got["_receive"]; ok {
		t.Error("the receive was told a receive")
	}
	p.started(p.b, run, recv)

	// The send waits for the receive to have written its folder (and to wait at its await step).
	folder := `D:\\VMs\\guest-1`
	outputs := `,"outputs":[{"index":0,"kind":"folder","value":"` + folder + `","step":0,"state":"exists","leftoverCandidate":true},{"index":1,"kind":"switch","value":"a1b2c3d4-0000-4000-8000-000000000001=LAN","step":0,"state":"exists","leftoverCandidate":false}]`
	entry := pairEntry(recv, "migrate_receive", "running", atAwait)
	p.status(p.b, "["+entry[:len(entry)-1]+`,"outputs":[]}]`, `[]`, 0)
	_, err = p.moveSend(p.admin, send, recv)
	refusedWith(t, "no folder yet", err, hyperv.CodeReceiveNotReady)
	p.status(p.b, "["+entry[:len(entry)-1]+outputs+"}]", `[]`, 0)
	srun, err := p.moveSend(p.admin, send, recv)
	if err != nil {
		t.Fatal(err)
	}
	sp := p.jobParams(srun.JobID)
	r, _ := sp["_receive"].(map[string]any)
	sw, _ := r["switches"].([]any)
	if r == nil || r["folder"] != `D:\VMs\guest-1` || r["reservedBytes"] != float64(2048<<20) || len(sw) != 1 {
		t.Fatalf("send's _receive: %v", sp["_receive"])
	}
	if s0, _ := sw[0].(map[string]any); s0["adapterId"] != "a1b2c3d4-0000-4000-8000-000000000001" || s0["switchName"] != "LAN" {
		t.Errorf("send's switches: %v", sw)
	}
	if sp["_destination"] != "HV-B.contoso.test" {
		t.Errorf("send's destination: %v", sp["_destination"])
	}
	// Both halves are recorded and audited on both hosts.
	for _, op := range []uuid.UUID{recv, send} {
		if p.audited("hyperv.operation_recorded", op, p.a) == 0 || p.audited("hyperv.operation_recorded", op, p.b) == 0 {
			t.Errorf("%s is not audited on both hosts", op)
		}
	}
}

// An organization that allows unencrypted migration traffic moves without SMB: the audit rows say so, and the hosts are not asked to
// require it.
func TestHyperVMoveUnencryptedAllowed(t *testing.T) {
	p := pairFixtureNew(t)
	p.exec(`UPDATE organizations SET hyperv_allow_unencrypted_replica = true WHERE id = $1`, p.acme)
	p.hostRead(p.a, "HV-A", "contoso.test", false)
	p.hostRead(p.b, "HV-B", "contoso.test", false)
	p.read(p.a, "hyperv.vm_tpm_status", fmt.Sprintf(`{"vmId":%q}`, vmA), tpmStatus(false, false), time.Minute)
	recv := uuid.New()
	run, err := p.moveReceive(p.admin, recv, uuid.New())
	if err != nil {
		t.Fatal(err)
	}
	if got := p.jobParams(run.JobID); got["_requireEncryption"] != false {
		t.Errorf("_requireEncryption: %v", got["_requireEncryption"])
	}
	got := p.str(`SELECT details::text FROM audit_log WHERE action = 'hyperv.operation_recorded' AND target_id = $1 ORDER BY occurred_at LIMIT 1`, recv.String())
	if !strings.Contains(got, hyperv.MigrationEncryptionWarning) || !strings.Contains(got, "HV-B.contoso.test") {
		t.Errorf("the record's audit row: %s", got)
	}
}

// The check is a read on A: it names B by B's own report, and refuses without one.
func TestHyperVMoveCheckGate(t *testing.T) {
	p := pairFixtureNew(t)
	check := func(who access.Caller, peer uuid.UUID) (*WinmodRun, error) {
		params := fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"path":%q}`, vmA, peer, movePath)
		return p.svc.RunWinmod(p.ctx, who, WinmodInput{DeviceID: p.a, Action: "hyperv.vm_migrate_check", Params: []byte(params)})
	}
	_, err := check(p.admin, p.b)
	refusedWith(t, "no read of B", err, hyperv.CodeMigrationStateUnknown)
	if _, err := check(p.admin, p.a); err == nil {
		t.Error("the host itself was accepted as the other host")
	}
	if _, err := check(p.admin, uuid.New()); err == nil {
		t.Error("an unknown computer was accepted")
	}
	p.hostRead(p.b, "HV-B", "contoso.test", false)
	// A Site Administrator of HQ has no permission at Branch.
	if _, err := check(p.siteAdmin, p.b); err == nil {
		t.Error("the other host's site needs the permission too")
	}
	run, err := check(p.admin, p.b)
	if err != nil {
		t.Fatal(err)
	}
	if got := p.jobParams(run.JobID); got["_destination"] != "HV-B.contoso.test" {
		t.Errorf("_destination: %v", got["_destination"])
	}
}
