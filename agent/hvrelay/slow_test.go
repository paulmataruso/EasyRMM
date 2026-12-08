package hvrelay

import (
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// A host that is slow to read must not leave the open waiting for the server's 30 second setup timeout: the proof of a guest
// address is cut off and refused with address_unknown.
func TestSlowHostAnswersAddressUnknown(t *testing.T) {
	e := winEnv(t, func(c *Config) { c.AuthorizeWait = 100 * time.Millisecond })
	e.host.onRead = func(int, *Snapshot) { time.Sleep(2 * time.Second) }
	start := time.Now()
	_, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0))
	if code(r) != "address_unknown" {
		t.Fatalf("got %q", code(r))
	}
	if took := time.Since(start); took > time.Second {
		t.Fatalf("the refusal took %s", took)
	}
	if e.target.dialCount() != 0 || e.dialCount() != 0 {
		t.Error("something was dialed before the refusal")
	}
}

// The server pings when the stream starts and then every 10 seconds; the agent's watchdog must outlast more than three missed
// pings, so one lost or late ping never ends a session.
func TestWatchdogOutlastsMissedPings(t *testing.T) {
	if hvaccess.LimitAgentWatchdogSeconds < 4*hvaccess.LimitPingSeconds {
		t.Errorf("watchdog %d s is less than four pings of %d s", hvaccess.LimitAgentWatchdogSeconds, hvaccess.LimitPingSeconds)
	}
}
