//go:build integration

package notify

import (
	"testing"
	"time"
)

// A policy change's hold after a restart (ADR-0053): the evaluator opens no
// alert until the server has served agents for ADR-0052's start delay, so a
// successor cannot open before then. The hold lasts PolicyHold past that, and
// the incident goes on when the successor opens inside it.
func TestAPolicyChangeHoldOutlastsARestart(t *testing.T) {
	f := newFx(t)
	r := newReceiver(t)
	f.rule(nil, "all", []Channel{f.platformHook(r, "psa")}, func(r *Rule) { r.OnAcknowledge = true })
	site := f.site(f.orgA, "Main", "UTC")
	dev := f.device(f.orgA, site, "SRV01")
	policy := f.offlinePolicy()

	first := f.alert(dev, &policy, "offline")
	f.planAndSend()
	f.resolveAlert(first, "policy_changed")
	f.plan()

	// The server restarted just now: it serves agents from here, and counts a
	// device as seen from five minutes after.
	started := f.now()
	f.svc.SetSeenFloor(func(time.Time) time.Time { return started.Add(5 * time.Minute) })

	// Past the plain hold, the resolution is still held.
	f.advance(PolicyHold + time.Minute)
	f.planAndSend()
	if f.n(`SELECT count(*) FROM alert_incidents WHERE id = $1 AND status = 'held'`, first) != 1 {
		t.Fatalf("the hold ended while the server could not have opened a successor: %s", f.str(`SELECT status FROM alert_incidents WHERE id = $1`, first))
	}
	// The successor opens after the plain hold would have ended: one incident.
	second := f.alert(dev, &policy, "offline")
	f.planAndSend()
	if got := f.events(r); len(got) != 1 {
		t.Fatalf("a successor after a restart sent something: %v", got)
	}
	if st := f.str(`SELECT status || ':' || alert_id FROM alert_incidents WHERE id = $1`, first); st != "open:"+second.String() {
		t.Fatalf("incident %s", st)
	}
}

// With no successor, the resolution is told once the extended hold ends, not before.
func TestAHeldResolutionIsToldAfterTheExtendedHold(t *testing.T) {
	f := newFx(t)
	r := newReceiver(t)
	f.rule(nil, "all", []Channel{f.platformHook(r, "psa")}, nil)
	site := f.site(f.orgA, "Main", "UTC")
	dev := f.device(f.orgA, site, "SRV01")
	policy := f.offlinePolicy()

	first := f.alert(dev, &policy, "offline")
	f.planAndSend()
	f.resolveAlert(first, "policy_changed")
	f.plan()
	started := f.now()
	f.svc.SetSeenFloor(func(time.Time) time.Time { return started.Add(5 * time.Minute) })

	f.advance(5*time.Minute + PolicyHold - time.Second)
	f.planAndSend()
	if got := f.events(r); len(got) != 1 {
		t.Fatalf("told before the extended hold ended: %v", got)
	}
	f.advance(2 * time.Second)
	f.planAndSend()
	if got := f.events(r); len(got) != 2 || got[1] != EventAlertResolved {
		t.Fatalf("not told after it: %v", got)
	}
}
