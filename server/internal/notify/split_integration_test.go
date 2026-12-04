//go:build integration

package notify

import (
	"encoding/json"
	"testing"

	"github.com/google/uuid"
)

// A webhook's 413 (ADR-0053): the delivery is split in two, once, and the
// halves keep its place, in order; a half answered 413 again fails.

// queueMessage puts an event delivery carrying m in the outbox.
func (f *fx) queueMessage(ch Channel, m Message, charged uuid.UUID) uuid.UUID {
	f.t.Helper()
	raw, err := json.Marshal(m)
	if err != nil {
		f.t.Fatal(err)
	}
	id := f.id(`INSERT INTO notification_deliveries (owner, charged_org, channel_id, kind, event, subjects, about, message, queued_at, next_attempt_at)
		VALUES ($1, $2, $3, 'event', 'alerts.opened', '{}', '{}', $4, $5, $6) RETURNING id`, uuid.Nil, charged, ch.ID, raw, f.svc.stamp(), f.now())
	f.exec(`INSERT INTO notification_delivery_recipients (delivery_id, recipient) VALUES ($1, $2)`, id, webhookRecipient)
	return id
}

func alerts(n int) []AlertItem {
	out := make([]AlertItem, n)
	for i := range out {
		out[i] = AlertItem{ID: uuid.New(), AlertID: uuid.New(), Name: "Disk full", Severity: "critical", Status: "open"}
	}
	return out
}

func (r *receiver) alertCounts() []int {
	var out []int
	for _, q := range r.got() {
		var b struct {
			Alerts []struct {
				ID string `json:"id"`
			} `json:"alerts"`
		}
		_ = json.Unmarshal(q.body, &b)
		out = append(out, len(b.Alerts))
	}
	return out
}

func TestA413SplitsTheDeliveryInTwoAndTheHalvesGoInOrder(t *testing.T) {
	f := newFx(t)
	r := newReceiver(t)
	r.maxAlerts = 2
	ch := f.platformHook(r, "psa")
	items := alerts(4)
	first := f.queueMessage(ch, Message{Subject: "s", Summary: "s", Alerts: items}, uuid.Nil)
	// Queued right after it, with its own message: it must still go after both halves.
	later := f.queueMessage(ch, Message{Subject: "later", Summary: "later", Alerts: items[:1]}, uuid.Nil)

	f.sendAll()
	// 413 for four, then each half of two, then the later delivery.
	if got := r.alertCounts(); len(got) != 4 || got[0] != 4 || got[1] != 2 || got[2] != 2 || got[3] != 1 {
		t.Fatalf("requests carried %v alerts", got)
	}
	var order []string
	for _, q := range r.got()[1:3] {
		var b struct {
			Alerts []struct {
				ID string `json:"id"`
			} `json:"alerts"`
		}
		_ = json.Unmarshal(q.body, &b)
		order = append(order, b.Alerts[0].ID)
	}
	if order[0] != items[0].ID.String() || order[1] != items[2].ID.String() {
		t.Errorf("the halves went out of order: %v", order)
	}
	if f.n(`SELECT count(*) FROM notification_deliveries WHERE status = 'sent'`) != 3 || f.n(`SELECT count(*) FROM notification_deliveries WHERE status = 'failed'`) != 0 {
		t.Fatal("not all sent")
	}
	if f.n(`SELECT count(*) FROM notification_deliveries WHERE id = $1 AND status = 'sent'`, first) != 1 || f.n(`SELECT count(*) FROM notification_deliveries WHERE id = $1 AND status = 'sent'`, later) != 1 {
		t.Error("the first half keeps the original delivery")
	}
	if f.n(`SELECT count(*) FROM notification_delivery_recipients WHERE status = 'sent'`) != 3 {
		t.Error("each half has its own outcome")
	}
	// A 413 is no reason to call the channel failing.
	if f.n(`SELECT count(*) FROM notification_channel_details WHERE channel_id = $1 AND failing`, ch.ID) != 0 {
		t.Error("the channel is failing")
	}
}

func TestAHalfAnswered413AgainFailsAndIsNotSplitFurther(t *testing.T) {
	f := newFx(t)
	r := newReceiver(t)
	r.maxAlerts = 1
	ch := f.platformHook(r, "psa")
	f.queueMessage(ch, Message{Subject: "s", Summary: "s", Alerts: alerts(4)}, uuid.Nil)
	f.sendAll()
	// Four, then the two halves of two: no more.
	if got := r.alertCounts(); len(got) != 3 || got[0] != 4 || got[1] != 2 || got[2] != 2 {
		t.Fatalf("requests carried %v alerts", got)
	}
	if f.n(`SELECT count(*) FROM notification_deliveries WHERE status = 'failed'`) != 2 {
		t.Fatal("the halves did not fail")
	}
}

func TestAOneAlertDeliveryAnswered413Fails(t *testing.T) {
	f := newFx(t)
	r := newReceiver(t)
	r.set(413, "")
	ch := f.platformHook(r, "psa")
	id := f.queueMessage(ch, Message{Subject: "s", Summary: "s", Alerts: alerts(1)}, uuid.Nil)
	f.sendAll()
	if len(r.got()) != 1 || f.n(`SELECT count(*) FROM notification_deliveries WHERE id = $1 AND status = 'failed'`, id) != 1 {
		t.Fatalf("%d requests", len(r.got()))
	}
	if f.n(`SELECT count(*) FROM notification_deliveries`) != 1 {
		t.Error("a delivery with nothing to divide was split")
	}
}

func TestAnOutageDeliveryDividesItsFoldedAlerts(t *testing.T) {
	f := newFx(t)
	r := newReceiver(t)
	r.maxAlerts = 3
	ch := f.platformHook(r, "psa")
	ids := []uuid.UUID{uuid.New(), uuid.New(), uuid.New(), uuid.New(), uuid.New(), uuid.New()}
	f.queueMessage(ch, Message{Subject: "s", Summary: "s", Outage: &OutageItem{ID: uuid.New(), Site: "Main", Devices: 6, AlertIDs: ids}}, uuid.Nil)
	f.sendAll()
	if len(r.got()) != 3 || f.n(`SELECT count(*) FROM notification_deliveries WHERE status = 'sent'`) != 2 {
		t.Fatalf("%d requests", len(r.got()))
	}
	if n := countFolded(r.got()[1].body) + countFolded(r.got()[2].body); n != 6 {
		t.Errorf("the halves carried %d of 6 alert ids", n)
	}
}
