package replica

import (
	"encoding/json"
	"strings"
	"testing"
)

// B1 and M5: the undo of a reversal does nothing while the VM is still a replica (a refusal there stranded the primary off and prepared), the undo
// of a failover or a preparation stops the work task of its step first and acts only a minute after it was stopped, and none of them waits.
func TestRollbackIsSafeAndNeverStrands(t *testing.T) {
	s := readFile(t, "src/steps.psm1")
	fn := func(name string) string {
		i := strings.Index(s, "function "+name)
		if i < 0 {
			t.Fatalf("no %s", name)
		}
		rest := s[i:]
		if j := strings.Index(rest[1:], "\nfunction "); j >= 0 {
			rest = rest[:j+1]
		}
		return rest
	}
	rev := fn("Undo-replica_undo_reverse")
	noop := strings.Index(rev, "-eq 'replica') { return }")
	if noop < 0 || noop > strings.Index(rev, "replica_cannot_undo") {
		t.Error("the undo of the reversal is not a no-op while the mode is replica, before it refuses")
	}
	for _, name := range []string{"Undo-replica_undo_failover", "Undo-replica_undo_prepare"} {
		if !strings.Contains(fn(name), "Stop-RpWork $E $Step") {
			t.Errorf("%s does not stop the work task of its step first", name)
		}
	}
	// A failover that was completed is not undone (the way on is to reverse), and only a failover that waits for completion is canceled.
	fo := fn("Undo-replica_undo_failover")
	if !strings.Contains(fo, "failed_over_waiting_completion") || !strings.Contains(fo, "replica_cannot_undo") {
		t.Error("the undo of the failover cancels more than a failover that waits for completion, or does not refuse a completed one")
	}
	w := fn("Stop-RpWork")
	for _, want := range []string{"Stop-ScheduledTask", "Unregister-ScheduledTask", "state = 'stopped'", "replica_not_settled", "replica_work_running", "-lt 1"} {
		if !strings.Contains(w, want) {
			t.Errorf("Stop-RpWork lacks %s", want)
		}
	}
}

// What the server's failover rules read and what a person is warned of (M8, M1): the host-wide read carries each VM's power state and the host's
// own full name; a VM's read carries what may keep a copy from starting on another host.
func TestStatusCarriesWhatTheServerAndThePersonNeed(t *testing.T) {
	b := readFile(t, "src/replica_status.body")
	for _, want := range []string{"power = (ConvertTo-EnumText $v.State)", "fqdn = (Get-RpFqdn)", "risks = @(Get-RpRisks $snap.vm)"} {
		if !strings.Contains(b, want) {
			t.Errorf("replica_status lacks %s", want)
		}
	}
	st := Status{Host: &HostStatus{FQDN: "hv1.corp.example", VMs: []ReplicatedVM{{ID: "a", Power: "off"}}}, VM: &VMStatus{Risks: []string{"vtpm"}}}
	raw, err := json.Marshal(st)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{`"fqdn":"hv1.corp.example"`, `"power":"off"`, `"risks":["vtpm"]`} {
		if !strings.Contains(string(raw), want) {
			t.Errorf("the status JSON lacks %s: %s", want, raw)
		}
	}
	lib := readFile(t, "src/lib.txt")
	for _, want := range []string{"TpmEnabled", "Shielded", "SecureBoot"} {
		if !strings.Contains(lib, want) {
			t.Errorf("Get-RpRisks lacks %s", want)
		}
	}
	// The plain actions that could break a planned failover go through the server's gate.
	for _, a := range Actions() {
		// The server reads the VM's real replication from the stored host-wide read, so the read must be stored.
		if a.Name == "hyperv.replica_status" && a.Freshness <= 0 {
			t.Error("replica_status is not stored: the server's failover rules would never have a read to rest on")
		}
		want := false
		switch a.Name {
		case "hyperv.replica_remove", "hyperv.replica_failover_test", "hyperv.replica_suspend", "hyperv.replica_resume", "hyperv.replica_resync",
			"hyperv.replica_failover_complete", "hyperv.replica_failover_rollback":
			want = true
		}
		if a.Gated != want {
			t.Errorf("%s: gated %v", a.Name, a.Gated)
		}
	}
}
