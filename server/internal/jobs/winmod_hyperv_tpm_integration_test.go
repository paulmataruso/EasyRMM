//go:build integration

package jobs

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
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

// The vTPM (ADR-0115 section 8, W3-6a) through the real winmod path and catalog against a real PostgreSQL: the grant's preflight (the other
// host's public guardian, read on it and injected; who may; what is recorded and audited) and the destination check of Replica's moves.

// The lab's thumbprints (HV1 owns the TPM; HV2 is the other host): public data.
const (
	tpmHV1Sign, tpmHV1Enc = "00D52EE525953A6BFC28830BF9CC8DB789C13F51", "997ECCD7DB61A935978B5797BA84C38EFF8F775A"
	tpmHV2Sign, tpmHV2Enc = "8A185E97DFCE9745935203776332944E5F69776A", "FE4D171E286E4A6503F9F06BD7B015A5607D91C1"
)

func guardianJSON(sign, enc string, here bool) string {
	return fmt.Sprintf(`{"name":"UntrustedGuardian","signingThumbprint":%q,"encryptionThumbprint":%q,"signingKeyHere":%t,"encryptionKeyHere":%t,"notAfter":null}`, sign, enc, here, here)
}

// tpmStatus is a vm_tpm_status of vmA: on (owned by HV1, with HV2 among its guardians when granted), or off.
func tpmStatus(on, granted bool) string {
	if !on {
		return fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1","generation":2,"state":"off","tpm":false,"encryptState":false,"shielded":false,"needsProtector":false,"clientAvailable":true,"protector":{"readable":false,"length":0,"sha256":"","owner":null,"guardians":[]},"hostCanOpen":null,"ownerHere":null}`, vmA)
	}
	guardians := "[]"
	if granted {
		guardians = "[" + guardianJSON(tpmHV2Sign, tpmHV2Enc, false) + "]"
	}
	return fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1","generation":2,"state":"off","tpm":true,"encryptState":false,"shielded":false,"needsProtector":true,"clientAvailable":true,"protector":{"readable":true,"length":5183,"sha256":"ab","owner":%s,"guardians":%s},"hostCanOpen":true,"ownerHere":true}`,
		vmA, guardianJSON(tpmHV1Sign, tpmHV1Enc, true), guardians)
}

func hostGuardiansJSON(sign, enc string) string {
	return fmt.Sprintf(`{"available":true,"guardians":[{"name":"UntrustedGuardian","signingThumbprint":%q,"encryptionThumbprint":%q,"signingKeyHere":true,"encryptionKeyHere":true,"notAfter":null,"local":true,"exportable":true,"importedByEasyRMM":false}],"hgs":{"mode":"local","guarded":false,"attestation":"passed","keyProtectionServerUrl":"","attestationServerUrl":""},"truncated":false}`, sign, enc)
}

var tpmMetadata = []byte(`<?xml version="1.0" encoding="utf-8"?><Metadata xmlns="http://schemas.microsoft.com/kps/2014/07"><!-- a stand-in --></Metadata>`)

func exportJSON(sign, enc string) string {
	sum := sha256.Sum256(tpmMetadata)
	return fmt.Sprintf(`{"name":"UntrustedGuardian","signingThumbprint":%q,"encryptionThumbprint":%q,"notAfter":null,"metadata":%q,"length":%d,"sha256":%q}`,
		sign, enc, base64.StdEncoding.EncodeToString(tpmMetadata), len(tpmMetadata), hex.EncodeToString(sum[:]))
}

// snapshot stores a read of the device, taken that long ago, under the params' key, as the server stores a read's result.
func (r *replicaFixture) snapshot(dev uuid.UUID, action, params, data string, age time.Duration) {
	r.t.Helper()
	key, err := winmod.ParamsKey([]byte(params))
	if err != nil {
		r.t.Fatal(err)
	}
	r.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = $2 AND params_hash = $3`, dev, action, key)
	r.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', $2, $3, now() - make_interval(secs => $4), false, $5)`,
		dev, action, key, age.Seconds(), data)
}

func (r *replicaFixture) vmTPM(dev uuid.UUID, data string, age time.Duration) {
	r.snapshot(dev, "hyperv.vm_tpm_status", fmt.Sprintf(`{"vmId":%q}`, vmA), data, age)
}

func (r *replicaFixture) grant(who access.Caller, op uuid.UUID, peer uuid.UUID) (*WinmodRun, error) {
	p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"startVm":true}`, op, vmA, peer)
	return r.run(who, r.primary, "hyperv.vm_tpm_grant_host", p, "hyperv.vm_tpm_grant_host:guest-1")
}

func TestWinmodHyperVTPMGrant(t *testing.T) {
	r := replicaFixtureNew(t)
	// Without the other host's reads there is nothing to inject: refused before any job or record exists.
	if code := conflictCode(t, func() error { _, err := r.grant(r.admin, uuid.New(), r.peer); return err }()); code != hyperv.CodeGuardianNotRead {
		t.Errorf("no reads of the other host: %s", code)
	}
	// Reads older than ten minutes are no reads.
	r.snapshot(r.peer, "hyperv.guardian_export_public", `{}`, exportJSON(tpmHV2Sign, tpmHV2Enc), 11*time.Minute)
	r.snapshot(r.peer, "hyperv.host_guardians", `{}`, hostGuardiansJSON(tpmHV2Sign, tpmHV2Enc), time.Minute)
	if code := conflictCode(t, func() error { _, err := r.grant(r.admin, uuid.New(), r.peer); return err }()); code != hyperv.CodeGuardianNotRead {
		t.Errorf("an old export: %s", code)
	}
	// An export that is not the host's local guardian (its guardian read shows another one) is refused.
	r.snapshot(r.peer, "hyperv.guardian_export_public", `{}`, exportJSON(tpmHV1Sign, tpmHV1Enc), time.Minute)
	if code := conflictCode(t, func() error { _, err := r.grant(r.admin, uuid.New(), r.peer); return err }()); code != hyperv.CodeGuardianMismatch {
		t.Errorf("another guardian: %s", code)
	}
	if n := r.count(`SELECT count(*) FROM hyperv_operations`); n != 0 {
		t.Fatalf("%d records after refusals", n)
	}
	r.snapshot(r.peer, "hyperv.guardian_export_public", `{}`, exportJSON(tpmHV2Sign, tpmHV2Enc), time.Minute)

	// hyperv.trust: a technician has none.
	if _, err := r.grant(r.tech, uuid.New(), r.peer); err == nil {
		t.Error("a technician granted a TPM")
	}
	// The other host is another computer of this organization.
	if _, err := r.grant(r.admin, uuid.New(), r.primary); err == nil {
		t.Error("the host itself was accepted as the other host")
	}
	if _, err := r.grant(r.admin, uuid.New(), uuid.New()); err == nil {
		t.Error("an unknown computer was accepted as the other host")
	}

	op := uuid.New()
	run, err := r.grant(r.admin, op, r.peer)
	if err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("%v %v", err, e)
	}
	// The record is the host's alone: the other host is only read, so it is not held and is not a peer of the record.
	if r.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND kind = 'tpm_grant' AND device_id = $2 AND peer_device_ids = '{}' AND hold AND job_id = $3`,
		op, r.primary, run.JobID) != 1 {
		t.Error("no record of the grant, or it names a peer, or does not hold")
	}
	held, err := r.hv.HeldDevices(r.ctx, []uuid.UUID{r.primary, r.peer})
	if err != nil || !held[r.primary] || held[r.peer] {
		t.Errorf("held %v, %v", held, err)
	}
	// The job carries the other host's public guardian, its thumbprints and the guardian's name, inside the signed parameters.
	p := r.jobParams(run.JobID)
	if p["_guardian"] != base64.StdEncoding.EncodeToString(tpmMetadata) || jsonOf(p["_guardianThumbprints"]) != fmt.Sprintf(`{"encryption":%q,"signing":%q}`, tpmHV2Enc, tpmHV2Sign) ||
		p["_guardianName"] != "EasyRMM HV-PEER "+op.String()[:8] {
		t.Errorf("params %v", p)
	}
	// The audit rows name the other host and the guardian's thumbprints, length and SHA-256, never the guardian itself.
	sum := sha256.Sum256(tpmMetadata)
	row := r.str(`SELECT details::text FROM audit_log WHERE action = 'hyperv.operation_recorded' AND target_id = $1`, op.String())
	for _, want := range []string{"HV-PEER", tpmHV2Sign, tpmHV2Enc, hex.EncodeToString(sum[:]), fmt.Sprintf(`"guardianLength": %d`, len(tpmMetadata))} {
		if !strings.Contains(row, want) {
			t.Errorf("the record's audit row has no %q: %s", want, row)
		}
	}
	if n := r.count(`SELECT count(*) FROM audit_log WHERE details::text LIKE '%'||$1||'%'`, base64.StdEncoding.EncodeToString(tpmMetadata)[:40]); n != 0 {
		t.Errorf("%d audit rows hold the guardian", n)
	}
	// A pre-journal refusal of the host settles the record as not started.
	r.complete(r.primary, run.RunID, hvLine(false, "", `{"code":"vm_must_be_off","message":"Turn the virtual machine off first."}`))
	if st := r.state(op); st != hyperv.StateNotStarted {
		t.Errorf("record state %s after vm_must_be_off", st)
	}
}

// Replica sends a VM's copy to another host: enabling, the planned failover and its switch-over are refused when that host cannot open the
// VM's TPM, and when the reads that would say are missing.
func TestWinmodHyperVReplicaTPMCheck(t *testing.T) {
	r := replicaFixtureNew(t)
	r.allow(true)
	enable := func() error {
		_, err := r.enable(r.admin, uuid.New(), `,"frequencySeconds":"300","recoveryPoints":0,"compression":true`)
		return err
	}
	// The VM's TPM read is missing: the server cannot tell.
	r.exec(`DELETE FROM windows_module_snapshots WHERE action = 'hyperv.vm_tpm_status'`)
	if code := conflictCode(t, enable()); code != hyperv.CodeTPMStateUnknown {
		t.Errorf("no TPM read: %s", code)
	}
	// On, local only; the replica host's guardians are read and hold no key of it.
	r.vmTPM(r.primary, tpmStatus(true, false), time.Minute)
	if code := conflictCode(t, enable()); code != hyperv.CodeTPMStateUnknown {
		t.Errorf("no read of the replica host's guardians: %s", code)
	}
	r.snapshot(r.peer, "hyperv.host_guardians", `{}`, hostGuardiansJSON(tpmHV2Sign, tpmHV2Enc), time.Minute)
	if code := conflictCode(t, enable()); code != hyperv.CodeReplicaTPMUnprotected {
		t.Errorf("a replica host that cannot open it: %s", code)
	}
	if code := conflictCode(t, func() error { _, err := r.planned(r.admin, uuid.New(), ""); return err }()); code != hyperv.CodeTPMDestinationCannotOpen {
		t.Errorf("a planned failover to a host that cannot open it: %s", code)
	}
	// An old read of the VM is no read.
	r.vmTPM(r.primary, tpmStatus(true, true), 11*time.Minute)
	if code := conflictCode(t, enable()); code != hyperv.CodeTPMStateUnknown {
		t.Errorf("an old TPM read: %s", code)
	}
	if n := r.count(`SELECT count(*) FROM hyperv_operations`); n != 0 {
		t.Fatalf("%d records after refusals", n)
	}
	// Granted: the replica host's guardian is in the protector, with its key there.
	r.vmTPM(r.primary, tpmStatus(true, true), time.Minute)
	if err := enable(); err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("a replica host that can open it: %v %v", err, e)
	}
}
