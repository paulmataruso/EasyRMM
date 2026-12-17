package hyperv

import (
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/replica"
)

// The server's lists of replica actions are the package's: every action of it that starts an operation is gated, only the two that replicate
// over Kerberos and HTTP read the organization's setting, and the three that name another host take it as a parameter.
func TestReplicaListsMatchThePackage(t *testing.T) {
	for _, a := range replica.Actions() {
		if got := isReplicaOperation(a.Name); got != (a.Operation != "") {
			t.Errorf("%s: gated %v, operation %q", a.Name, got, a.Operation)
		}
		wantOptIn := a.Name == "hyperv.replica_configure_host" || a.Name == "hyperv.replica_enable"
		if replicaNeedsOptIn(a.Name) != wantOptIn {
			t.Errorf("%s: opt-in %v", a.Name, replicaNeedsOptIn(a.Name))
		}
		peer := false
		for _, p := range a.Params {
			peer = peer || p.Name == "peerDeviceId"
		}
		if replicaTwoHost(a.Name) != peer {
			t.Errorf("%s: two hosts %v, peerDeviceId %v", a.Name, replicaTwoHost(a.Name), peer)
		}
	}
	for _, n := range []string{"hyperv.vm_create", "hyperv.op_resume", "hyperv.replica_status", "hyperv.replica_remove", "hyperv.replica_failover_test", ""} {
		if isReplicaOperation(n) {
			t.Errorf("%q is gated as a replica operation", n)
		}
	}
}

func TestServerIsHost(t *testing.T) {
	for _, c := range []struct {
		server, device string
		want           bool
	}{
		{"hv2", "HV2", true},
		{"HV2.corp.example", "hv2", true},
		{"hv2.corp.example", "HV2.other.example", true},
		{"hv2", "HV20", false},
		{"hv", "HV2", false},
		{"hv2.corp.example", "hv3", false},
		{"", "hv3", false},
	} {
		if got := serverIsHost(c.server, c.device); got != c.want {
			t.Errorf("%q and %q: %v", c.server, c.device, got)
		}
	}
}

func TestFailoverOrder(t *testing.T) {
	primary, replicaHost := uuid.New(), uuid.New()
	prepared := replicaRecord{Kind: kindReplicaPlanned, State: "succeeded", Host: primary, Mode: modePrepare}
	code := func(err error) string {
		t.Helper()
		var ae *apperr.Error
		if !errors.As(err, &ae) || ae.Kind != apperr.KindConflict {
			t.Fatalf("not a conflict: %v", err)
		}
		return ae.Code
	}
	sw := func(recs ...replicaRecord) error { return failoverOrder("switch", recs, replicaHost, primary) }
	cancel := func(recs ...replicaRecord) error { return failoverOrder(modeCancel, recs, primary, replicaHost) }

	// Switching over: only right after a preparation that succeeded, on the primary.
	if err := sw(prepared); err != nil {
		t.Errorf("after a preparation: %v", err)
	}
	if err := sw(prepared, replicaRecord{Kind: "replica_enable", State: "succeeded", Host: primary}); err != nil {
		t.Errorf("after the enable that came before: %v", err)
	}
	for name, recs := range map[string][]replicaRecord{
		"nothing":                              nil,
		"only an enable":                       {{Kind: "replica_enable", State: "succeeded", Host: primary}},
		"a preparation open":                   {{Kind: kindReplicaPlanned, State: "running", Host: primary, Mode: modePrepare}},
		"a preparation that failed":            {{Kind: kindReplicaPlanned, State: "failed", Host: primary, Mode: modePrepare}},
		"an interrupted one":                   {{Kind: kindReplicaPlanned, State: "interrupted", Host: primary, Mode: modePrepare}},
		"a preparation cancelled":              {{Kind: kindReplicaPlanned, State: "succeeded", Host: primary, Mode: modeCancel}, prepared},
		"already switched":                     {{Kind: kindReplicaReverse, State: "succeeded", Host: replicaHost}, prepared},
		"a switch that is open":                {{Kind: kindReplicaReverse, State: "running", Host: replicaHost}, prepared},
		"a preparation of the other direction": {{Kind: kindReplicaPlanned, State: "succeeded", Host: replicaHost, Mode: modePrepare}},
	} {
		if got := code(sw(recs...)); got != CodeFailoverNotPrepared {
			t.Errorf("switch over after %s: %s", name, got)
		}
	}
	// A switch-over that changed nothing (it never started, or was rolled back) leaves the preparation in force.
	for _, st := range []string{"not_started", "rolled_back"} {
		if err := sw(replicaRecord{Kind: kindReplicaReverse, State: st, Host: replicaHost}, prepared); err != nil {
			t.Errorf("switch over after a reverse that was %s: %v", st, err)
		}
	}

	// Cancelling: only while nothing has switched over.
	if err := cancel(prepared); err != nil {
		t.Errorf("cancel a preparation: %v", err)
	}
	if err := cancel(replicaRecord{Kind: kindReplicaReverse, State: "rolled_back", Host: replicaHost}, prepared); err != nil {
		t.Errorf("cancel after a rolled back switch-over: %v", err)
	}
	for _, st := range []string{"running", "interrupted", "succeeded", "failed", "unknown"} {
		if got := code(cancel(replicaRecord{Kind: kindReplicaReverse, State: st, Host: replicaHost}, prepared)); got != CodeFailoverSwitched {
			t.Errorf("cancel after a switch-over that is %s: %s", st, got)
		}
	}
	for name, recs := range map[string][]replicaRecord{
		"nothing":          nil,
		"a running one":    {{Kind: kindReplicaPlanned, State: "running", Host: primary, Mode: modePrepare}},
		"one cancelled":    {{Kind: kindReplicaPlanned, State: "succeeded", Host: primary, Mode: modeCancel}, prepared},
		"the other host's": {{Kind: kindReplicaPlanned, State: "succeeded", Host: replicaHost, Mode: modePrepare}},
	} {
		if got := code(cancel(recs...)); got != CodeFailoverNotPrepared {
			t.Errorf("cancel after %s: %s", name, got)
		}
	}
	// What the rule does not govern is left alone.
	if err := failoverOrder("", nil, primary, replicaHost); err != nil {
		t.Error(err)
	}
}
