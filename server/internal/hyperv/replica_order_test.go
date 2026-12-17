package hyperv

import (
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func TestServerIsHost(t *testing.T) {
	for _, c := range []struct {
		server, device, fqdn string
		want                 bool
	}{
		{"hv2", "HV2", "", true},
		{"HV2", "hv2.corp.example", "", true},
		{"hv2", "HV20", "", false},
		{"hv", "HV2", "", false},
		{"", "hv3", "", false},
		// A name with dots must be the host's own full name: another domain's host with the same first label is not it (M1).
		{"hv2.corp.example", "hv2", "hv2.corp.example", true},
		{"HV2.Corp.Example", "hv2", "hv2.corp.example", true},
		{"hv2.attacker.example", "hv2", "hv2.corp.example", false},
		{"hv2.attacker.example", "hv2", "", false},
		{"hv2.corp.example", "hv2", "", false},
	} {
		if got := serverIsHost(c.server, c.device, c.fqdn); got != c.want {
			t.Errorf("%q, %q, %q: %v", c.server, c.device, c.fqdn, got)
		}
	}
	if err := checkReplicaServer("hv2", "HV2", ""); err != nil {
		t.Errorf("a short name: %v", err)
	}
	if err := checkReplicaServer("hv2.corp.example", "HV2", "hv2.corp.example"); err != nil {
		t.Errorf("the reported full name: %v", err)
	}
	if err := checkReplicaServer("hv2.corp.example", "hv2.corp.example", ""); err != nil {
		t.Errorf("a device named by its full name: %v", err)
	}
	if got := conflict(t, checkReplicaServer("hv2.attacker.example", "HV2", "hv2.corp.example")); got != "replica_server_mismatch" {
		t.Errorf("another domain's host: %q", got)
	}
	if got := conflict(t, checkReplicaServer("hv2.corp.example", "HV2", "")); got != CodeReplicaServer {
		t.Errorf("a full name nobody has reported: %q", got)
	}
}

func conflict(t *testing.T, err error) string {
	t.Helper()
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Kind != apperr.KindConflict {
		t.Fatalf("not a conflict: %v", err)
	}
	return ae.Code
}

// The seen states of the other host (what the rules read).
var (
	seenPrepared  = seenVM{Known: true, Mode: "primary", State: "prepared_for_failover", Power: "off"}
	seenReplicate = seenVM{Known: true, Mode: "replica", State: "replicating", Power: "off"}
	seenFailedOvr = seenVM{Known: true, Mode: "replica", State: "failed_over_waiting_completion", Power: "off"}
	seenReversed  = seenVM{Known: true, Mode: "primary", State: "replicating", Power: "running"}
)

// Switching over (the replica host's half of a planned failover): a succeeded preparation, not stale, AND the primary really prepared and off.
func TestSwitchOverRestsOnTheRealStateOfThePrimary(t *testing.T) {
	primary := uuid.New()
	prepared := replicaRecord{Kind: kindReplicaPlanned, State: "succeeded", Host: primary, Mode: modePrepare, Age: time.Minute}
	sw := func(other seenVM, recs ...replicaRecord) error { return failoverOrder("switch", recs, primary, other) }

	if err := sw(seenPrepared, prepared); err != nil {
		t.Errorf("a prepared primary after a succeeded preparation: %v", err)
	}
	// B5: the preparation was cancelled outside EasyRMM; the record still says succeeded, the primary runs again: refused.
	for name, other := range map[string]seenVM{
		"cancelled outside, replicating again": {Known: true, Mode: "primary", State: "replicating", Power: "off"},
		"cancelled outside and started":        {Known: true, Mode: "primary", State: "replicating", Power: "running"},
		"prepared but the VM runs":             {Known: true, Mode: "primary", State: "prepared_for_failover", Power: "running"},
		"gone (replication removed)":           {Known: true, Mode: "none"},
		"already a replica":                    seenReplicate,
	} {
		if got := conflict(t, sw(other, prepared)); got != CodeFailoverNotPrepared {
			t.Errorf("%s: %s", name, got)
		}
	}
	// No fresh read of the primary: never on the record alone.
	if got := conflict(t, sw(seenVM{}, prepared)); got != CodeReplicaStateUnknown {
		t.Errorf("no read of the primary: %s", got)
	}
	// A preparation that is too old.
	old := prepared
	old.Age = PreparedMaxAge + time.Minute
	if got := conflict(t, sw(seenPrepared, old)); got != CodeFailoverStale {
		t.Errorf("a stale preparation: %s", got)
	}
	// The order rule of the record is kept.
	for name, recs := range map[string][]replicaRecord{
		"nothing":                              nil,
		"only an enable":                       {{Kind: "replica_enable", State: "succeeded", Host: primary}},
		"a preparation open":                   {{Kind: kindReplicaPlanned, State: "running", Host: primary, Mode: modePrepare}},
		"a preparation that failed":            {{Kind: kindReplicaPlanned, State: "failed", Host: primary, Mode: modePrepare}},
		"a preparation cancelled":              {{Kind: kindReplicaPlanned, State: "succeeded", Host: primary, Mode: modeCancel}, prepared},
		"already switched":                     {{Kind: kindReplicaReverse, State: "succeeded"}, prepared},
		"a preparation of the other direction": {{Kind: kindReplicaPlanned, State: "succeeded", Host: uuid.New(), Mode: modePrepare}},
	} {
		if got := conflict(t, sw(seenPrepared, recs...)); got != CodeFailoverNotPrepared {
			t.Errorf("switch over after %s: %s", name, got)
		}
	}
	// A switch-over that did not finish leaves the preparation in force and may be tried again (the host's own table and the primary's real state
	// judge it): not started, rolled back, or failed or closed after any step.
	for name, r := range map[string]replicaRecord{
		"not started":                {Kind: kindReplicaReverse, State: "not_started"},
		"rolled back":                {Kind: kindReplicaReverse, State: "rolled_back"},
		"failed after its failover":  {Kind: kindReplicaReverse, State: "failed", FailOver: "done"},
		"abandoned before it began":  {Kind: kindReplicaReverse, State: "abandoned", FailOver: "pending"},
		"closed with no steps known": {Kind: kindReplicaReverse, State: "abandoned"},
	} {
		if err := sw(seenPrepared, r, prepared); err != nil {
			t.Errorf("switch over after a reverse that was %s: %v", name, err)
		}
	}
}

// Cancelling (Stop-VMFailover on the primary): B1 and B2. The primary's own table allows it only while it really is prepared, so the server does
// not ask for a succeeded preparation; it refuses only for a switch-over that really happened or may have.
func TestCancelRestsOnTheRealStateOfTheReplicaHost(t *testing.T) {
	primary, replicaHost := uuid.New(), uuid.New()
	cancel := func(other seenVM, recs ...replicaRecord) error {
		return failoverOrder(modeCancel, recs, primary, other)
	}
	prep := func(state string) replicaRecord {
		return replicaRecord{Kind: kindReplicaPlanned, State: state, Host: primary, Mode: modePrepare}
	}

	// B2: whatever the preparation's record says (lost, running, interrupted, failed, abandoned, none at all), a primary that really is prepared
	// can be cancelled while the replica host has not switched over.
	for _, state := range []string{"succeeded", "failed", "abandoned", "interrupted", "unknown", "running", "canceled", "rolled_back"} {
		if err := cancel(seenReplicate, prep(state)); err != nil {
			t.Errorf("cancel with a preparation that is %s and a replica host that replicates: %v", state, err)
		}
	}
	if err := cancel(seenReplicate); err != nil {
		t.Errorf("cancel with no record at all: %v", err)
	}
	// B1: the switch-over failed (its reversal failed) and was rolled back or closed: the replica host is a replica again, so cancel works,
	// whatever the record of the reverse says.
	for _, st := range []string{"failed", "abandoned", "interrupted", "unknown", "canceled", "rolled_back", "not_started"} {
		if err := cancel(seenReplicate, replicaRecord{Kind: kindReplicaReverse, State: st, Host: replicaHost, FailOver: "done"}, prep("succeeded")); err != nil {
			t.Errorf("cancel after a reverse that is %s, with the replica host replicating again: %v", st, err)
		}
	}
	// The replica host really has switched over: refused, whatever the records say (even if they say nothing).
	for name, other := range map[string]seenVM{"failed over, waiting": seenFailedOvr, "reversed": seenReversed, "failed over": {Known: true, Mode: "replica", State: "failed_over"}} {
		if got := conflict(t, cancel(other, prep("succeeded"))); got != CodeFailoverSwitched {
			t.Errorf("cancel with the replica host %s: %s", name, got)
		}
		if got := conflict(t, cancel(other)); got != CodeFailoverSwitched {
			t.Errorf("cancel with the replica host %s and no records: %s", name, got)
		}
	}
	// A replication that is not one of those shows nothing of a switch-over.
	if got := conflict(t, cancel(seenVM{Known: true, Mode: "test_replica", State: "replicating"}, prep("succeeded"))); got != CodeReplicaStateUnknown {
		t.Errorf("a test replica: %s", got)
	}
	// The replica host has no replication of the VM any more: nothing can have switched over.
	if err := cancel(seenVM{Known: true, Mode: "none"}, prep("succeeded")); err != nil {
		t.Errorf("no replica: %v", err)
	}

	// B3 and no fresh read (the replica host is offline): the records say whether a switch-over began.
	if err := cancel(seenVM{}, prep("succeeded")); err != nil {
		t.Errorf("replica host unread, nothing began: %v", err)
	}
	if err := cancel(seenVM{}, replicaRecord{Kind: kindReplicaReverse, State: "rolled_back", Host: replicaHost, FailOver: "rolled_back"}, prep("succeeded")); err != nil {
		t.Errorf("replica host unread, a switch-over rolled back: %v", err)
	}
	if err := cancel(seenVM{}, replicaRecord{Kind: kindReplicaReverse, State: "abandoned", Host: replicaHost, FailOver: "pending"}, prep("succeeded")); err != nil {
		t.Errorf("replica host unread, a switch-over that never began its failover: %v", err)
	}
	if got := conflict(t, cancel(seenVM{}, replicaRecord{Kind: kindReplicaReverse, State: "succeeded", Host: replicaHost}, prep("succeeded"))); got != CodeFailoverSwitched {
		t.Errorf("replica host unread, a switch-over done: %s", got)
	}
	for _, st := range []string{"failed", "abandoned", "interrupted", "unknown"} {
		if got := conflict(t, cancel(seenVM{}, replicaRecord{Kind: kindReplicaReverse, State: st, Host: replicaHost, FailOver: "done"}, prep("succeeded"))); got != CodeReplicaStateUnknown {
			t.Errorf("replica host unread, a switch-over that is %s after its failover began: %s", st, got)
		}
	}
	// What the rule does not govern is left alone.
	if err := failoverOrder("", nil, replicaHost, seenVM{}); err != nil {
		t.Error(err)
	}
}

func TestReverseEffect(t *testing.T) {
	for _, c := range []struct {
		state, failOver string
		want            effect
	}{
		{"not_started", "", effNone}, {"rolled_back", "done", effNone}, {"succeeded", "", effSwitched},
		{"failed", "pending", effNone}, {"failed", "skipped", effNone}, {"abandoned", "rolled_back", effNone},
		{"failed", "failed", effUnknown}, {"failed", "done", effUnknown}, {"abandoned", "", effUnknown}, {"running", "running", effUnknown},
	} {
		if got := reverseEffect(replicaRecord{Kind: kindReplicaReverse, State: c.state, FailOver: c.failOver}); got != c.want {
			t.Errorf("%s/%s: %v, want %v", c.state, c.failOver, got, c.want)
		}
	}
}

// M4: removing a replication or starting a test is refused while a planned failover of the VM is in flight.
func TestFailoverInFlight(t *testing.T) {
	host := uuid.New()
	prep := replicaRecord{Kind: kindReplicaPlanned, State: "succeeded", Host: host, Mode: modePrepare, Age: time.Minute}
	cancelled := replicaRecord{Kind: kindReplicaPlanned, State: "succeeded", Host: host, Mode: modeCancel}
	for name, c := range map[string]struct {
		recs []replicaRecord
		want bool
	}{
		"nothing":                         {nil, false},
		"only an enable":                  {[]replicaRecord{{Kind: "replica_enable", State: "succeeded"}}, false},
		"prepared, not switched":          {[]replicaRecord{prep}, true},
		"prepared long ago":               {[]replicaRecord{{Kind: kindReplicaPlanned, State: "succeeded", Mode: modePrepare, Age: 2 * PreparedMaxAge}}, false},
		"a preparation open":              {[]replicaRecord{{Kind: kindReplicaPlanned, State: "running", Mode: modePrepare}}, true},
		"a switch-over open":              {[]replicaRecord{{Kind: kindReplicaReverse, State: "running"}, prep}, true},
		"a switch-over that failed":       {[]replicaRecord{{Kind: kindReplicaReverse, State: "failed", FailOver: "done"}, prep}, true},
		"a switch-over rolled back":       {[]replicaRecord{{Kind: kindReplicaReverse, State: "rolled_back"}, prep}, true},
		"switched over and done":          {[]replicaRecord{{Kind: kindReplicaReverse, State: "succeeded"}, prep}, false},
		"cancelled after the preparation": {[]replicaRecord{cancelled, prep}, false},
	} {
		if got := failoverInFlight(c.recs); got != c.want {
			t.Errorf("%s: %v, want %v", name, got, c.want)
		}
	}
}

func TestReplicaHostSeen(t *testing.T) {
	vm := "11111111-1111-1111-1111-111111111111"
	h := replicaHost{Fresh: true, VMs: []seenRow{{ID: vm, Mode: "primary", State: "prepared_for_failover", Power: "off"}, {ID: "x", Mode: "test_replica"}}}
	if got := h.seen(vm); !got.Known || got.State != "prepared_for_failover" || got.Power != "off" {
		t.Errorf("%+v", got)
	}
	if got := h.seen("22222222-2222-2222-2222-222222222222"); !got.Known || got.Mode != "none" {
		t.Errorf("a VM a complete read does not list has no replication: %+v", got)
	}
	cut := h
	cut.Truncated = true
	if cut.seen("22222222-2222-2222-2222-222222222222").Known {
		t.Error("a cut read says nothing of a VM it does not list")
	}
	if (replicaHost{VMs: h.VMs}).seen(vm).Known {
		t.Error("a read that is not fresh is no evidence")
	}
	if !h.hasTest() || (replicaHost{VMs: h.VMs}).hasTest() {
		t.Error("a test replica is seen only in a fresh read")
	}
}
