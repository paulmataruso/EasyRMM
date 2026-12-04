package hardware

import (
	"testing"
	"time"
)

func TestMemTestFrom(t *testing.T) {
	at := time.Date(2026, 12, 1, 9, 14, 3, 0, time.UTC)
	// Newest first: an unrelated event is skipped, the newest result decides.
	got := memTestFrom([]wheaEvent{{ID: 1000, At: at.Add(time.Hour)}, {ID: memTestErrors, At: at}, {ID: memTestNoErrors, At: at.Add(-48 * time.Hour)}})
	if got == nil || !got.Errors || got.At == nil || !got.At.Equal(at) {
		t.Errorf("%+v", got)
	}
	if got := memTestFrom([]wheaEvent{{ID: memTestNoErrors}}); got == nil || got.Errors || got.At != nil {
		t.Errorf("clean, no time: %+v", got)
	}
	// A computer that never ran the test reports nothing, not a pass.
	if memTestFrom(nil) != nil || memTestFrom([]wheaEvent{{ID: 1000}}) != nil {
		t.Error("a result from no result")
	}
	// The event's XML is read as WHEA's are.
	ev, err := parseWHEAEvent([]byte(`<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>1201</EventID><Level>4</Level><TimeCreated SystemTime="2026-12-01T09:14:03.123456700Z"/></System></Event>`))
	if err != nil || ev.ID != 1201 {
		t.Errorf("%+v %v", ev, err)
	}
}
