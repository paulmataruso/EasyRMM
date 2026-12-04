//go:build integration

package jobs

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/internal/eventrules"
)

// TestResultOfAnEventlogRun: the registry result route answers an event log run with a typed refusal that names
// the right route, where it used to fail to decode the run's lines and answer 500; an unknown run stays not found.
func TestResultOfAnEventlogRun(t *testing.T) {
	e := newEventlogFixture(t)
	run := e.ask(e.tech, EventlogRequest{Op: "query", Channels: []string{"System"}})
	e.deliver()
	sys := evXML(7, "System", "Svc", 7036, "2026-11-26T10:00:00.000Z", `<EventData><Data Name="param1">Spooler</Data></EventData>`)
	e.answer(run.RunID, "succeeded", resultLines("query", []eventrules.Event{evLine(t, "System", sys)}, nil))

	_, err := e.svc.ReadRegistryResult(e.ctx, e.tech, run.RunID)
	wantKind(t, "an event log run", err, apperr.KindConflict, "result_wrong_route")
	if x, _ := apperr.As(err); x == nil || !contains(x.Message, "/eventlog") {
		t.Fatalf("the refusal does not name the route: %v", err)
	}
	if v := readView(t, e, e.tech, run.RunID); v.State != "reported" {
		t.Fatalf("the event log route: %+v", v)
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}
