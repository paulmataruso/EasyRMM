//go:build integration

package monitoring

import (
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

func (m *meshFixture) skewed(device any, seconds int32, refusals int, ago time.Duration) {
	m.t.Helper()
	m.exec(`INSERT INTO device_clock_skew (device_id, refusals, first_at, last_at, last_skew_seconds) VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (device_id) DO UPDATE SET refusals = $2, first_at = $3, last_at = $4, last_skew_seconds = $5`,
		device, refusals, m.start.Add(-ago-time.Minute), m.start.Add(-ago), seconds)
}

func (m *meshFixture) clockAlerts() int {
	return m.count(`SELECT count(*) FROM alerts WHERE kind = 'clock_skew' AND status <> 'resolved'`)
}

// A device the server refuses for its clock gets one specific alert that says which way and how far, and it resolves
// when the refusals stop.
func TestClockSkewOpensUpdatesAndResolves(t *testing.T) {
	m := newMeshFixture(t)
	d := m.device(m.acme, m.hq, "laptop", 0)
	m.skewed(d, -7200, 12, 0)
	if r := m.at(0); m.clockAlerts() != 1 {
		t.Fatalf("first pass: %+v", r)
	}
	var detail, severity, name string
	var value float64
	if err := m.db.ReadTx(m.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(m.ctx, `SELECT detail, severity, name, value FROM alerts WHERE kind = 'clock_skew'`).Scan(&detail, &severity, &name, &value)
	}); err != nil {
		t.Fatal(err)
	}
	if severity != SeverityCritical || name != "Clock is wrong" || value != 7200 ||
		!strings.Contains(detail, "2.0 hours behind the server's") || !strings.Contains(detail, "12 times") || !strings.Contains(detail, "Time tab") {
		t.Errorf("alert: %q %q %v %q", severity, name, value, detail)
	}
	// Still refused later: one alert, its numbers follow.
	m.skewed(d, -7260, 20, 0)
	if r := m.at(0); m.clockAlerts() != 1 || m.count(`SELECT count(*) FROM alerts WHERE kind = 'clock_skew'`) != 1 {
		t.Fatalf("again: %+v, %d open", r, m.clockAlerts())
	}
	if m.count(`SELECT count(*) FROM alerts WHERE kind = 'clock_skew' AND last_value = 7260 AND detail LIKE '%20 times%'`) != 1 {
		t.Error("the alert did not follow the record")
	}
	// The refusals stop: the alert goes after the window.
	if r := m.at(SkewWindow - time.Minute - time.Second); m.clockAlerts() != 1 {
		t.Fatalf("inside the window: %+v", r)
	}
	if r := m.at(SkewWindow + time.Minute); m.clockAlerts() != 0 {
		t.Fatalf("after the window: %+v", r)
	}
	if m.count(`SELECT count(*) FROM alerts WHERE kind = 'clock_skew' AND resolution = 'cleared'`) != 1 {
		t.Error("the alert did not resolve as cleared")
	}
}

// While the server refuses a device for its clock, agent_silent does not open for it; the clock alert is the one.
func TestClockSkewInsteadOfAgentSilent(t *testing.T) {
	m := newMeshFixture(t)
	d := m.device(m.acme, m.hq, "server", 20)
	m.seen(d, 20*time.Minute)
	m.connect(d, true, 2*time.Hour)
	m.skewed(d, 3600, 40, 0)
	if r := m.at(0); m.clockAlerts() != 1 || m.alertOn(d, agentSilent) != nil {
		t.Fatalf("with the refusals: %+v", r)
	}
	// Not silent for another reason: once the refusals are old, agent_silent judges as ever.
	m.exec(`DELETE FROM device_clock_skew`)
	if r := m.at(time.Minute); m.alertOn(d, agentSilent) == nil {
		t.Fatalf("without the refusals: %+v", r)
	}
	if m.clockAlerts() != 0 {
		t.Error("the clock alert stayed")
	}
}

// The alert belongs to no policy, so deleting or turning off policies leaves it alone.
func TestClockSkewSurvivesPolicyReconcile(t *testing.T) {
	m := newMeshFixture(t)
	d := m.device(m.acme, m.hq, "laptop", 0)
	m.skewed(d, 900, 3, 0)
	m.at(0)
	m.exec(`DELETE FROM alert_policies`)
	if r := m.at(time.Minute); m.clockAlerts() != 1 {
		t.Fatalf("%+v: the alert was resolved with the policies", r)
	}
}

// No alert kind that no policy owns is resolved by a reconcile pass: a "Scheduled task failed" alert was resolved 30
// seconds after it opened ("policy_deleted") because its kind was missing from the list.
func TestPolicylessAlertsSurviveReconcile(t *testing.T) {
	m := newMeshFixture(t)
	d := m.device(m.acme, m.hq, "laptop", 0)
	for _, kind := range PolicylessKinds {
		m.exec(`INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
			VALUES (NULL, $1, 'event', $2, NULL, 0, 'warning', 's', 's', 'd', 0, 0, now())`, d, kind)
	}
	m.exec(`DELETE FROM alert_policies`)
	m.at(time.Minute)
	// clock_skew is the one that its own evaluator closes, when no refusals are recorded.
	if got := m.count(`SELECT count(*) FROM alerts WHERE status <> 'resolved' AND policy_id IS NULL AND kind <> 'clock_skew'`); got != len(PolicylessKinds)-1 {
		t.Fatalf("%d of %d policyless alerts are still open", got, len(PolicylessKinds)-1)
	}
	if m.count(`SELECT count(*) FROM alerts WHERE kind = 'task_failed' AND status <> 'resolved'`) != 1 {
		t.Error("the task_failed alert was resolved")
	}
}
