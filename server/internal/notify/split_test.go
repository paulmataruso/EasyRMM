package notify

import (
	"bytes"
	"testing"

	"github.com/google/uuid"
)

func TestHalvesDivideAlertsOrTheOutagesAlertsOnce(t *testing.T) {
	items := func(n int) []AlertItem {
		out := make([]AlertItem, n)
		for i := range out {
			out[i] = AlertItem{ID: uuid.New(), Name: "x"}
		}
		return out
	}
	a, b, ok := halves(Message{Subject: "s", Alerts: items(5)})
	if !ok || len(a.Alerts) != 2 || len(b.Alerts) != 3 || !a.Half || !b.Half || a.Subject != "s" || b.Subject != "s" {
		t.Fatalf("alerts: %v %+v %+v", ok, a, b)
	}
	// The first half's capacity is its length: nothing appended to it reaches the second.
	if cap(a.Alerts) != 2 {
		t.Errorf("capacity %d", cap(a.Alerts))
	}

	ids := []uuid.UUID{uuid.New(), uuid.New(), uuid.New(), uuid.New()}
	o := &OutageItem{Site: "Main", Devices: 4, AlertIDs: ids}
	a, b, ok = halves(Message{Outage: o})
	if !ok || len(a.Outage.AlertIDs) != 2 || len(b.Outage.AlertIDs) != 2 || a.Outage.Site != "Main" || len(o.AlertIDs) != 4 {
		t.Fatalf("outage: %v %+v %+v", ok, a.Outage, b.Outage)
	}
	if a.Outage.AlertIDs[0] != ids[0] || b.Outage.AlertIDs[0] != ids[2] {
		t.Error("the halves are not in order")
	}

	// A half is not split again, and one alert cannot be.
	if _, _, ok := halves(a); ok {
		t.Error("a half was split")
	}
	if _, _, ok := halves(Message{Alerts: items(1)}); ok {
		t.Error("one alert was split")
	}
	if _, _, ok := halves(Message{Outage: &OutageItem{AlertIDs: ids[:1]}}); ok {
		t.Error("an outage with one alert was split")
	}
	if _, _, ok := halves(Message{Subject: "a notice"}); ok {
		t.Error("a notice was split")
	}
}

// The id after a delivery's own sorts straight after it, so a half keeps its place.
func TestNextIDSortsStraightAfter(t *testing.T) {
	id := uuid.MustParse("11111111-2222-4333-8444-5555555555ff")
	next := nextID(id)
	if next.String() != "11111111-2222-4333-8444-555555555600" {
		t.Errorf("carry: %s", next)
	}
	if bytes.Compare(id[:], next[:]) >= 0 {
		t.Error("not after")
	}
	if id.String() != "11111111-2222-4333-8444-5555555555ff" {
		t.Error("the original changed")
	}
	if nextID(uuid.MustParse("11111111-2222-4333-8444-555555555500")).String() != "11111111-2222-4333-8444-555555555501" {
		t.Error("plain increment")
	}
}
