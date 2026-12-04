package logconfig

import (
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestAuditChangesNameOnlyWhatWritesAuditEvents(t *testing.T) {
	start, end := time.Unix(1000, 0), time.Unix(1060, 0)
	win := Report{Items: []Item{
		{ID: "audit." + AuditTable[0].Name, Status: StatusSet},
		{ID: "audit.command-lines", Status: StatusSet}, // a registry value: no audit event
		{ID: "audit." + AuditTable[1].Name, Status: StatusInPlace},
	}}
	got := win.AuditChanges(true, start, end)
	if len(got) != 2 || got[0].Kind != agentproto.ChangeAuditPolicy || !got[0].Time.Equal(start) || !got[1].Time.Equal(end) {
		t.Fatalf("%+v", got)
	}
	if n := len(Report{Items: []Item{{ID: "audit." + AuditTable[0].Name, Status: StatusInPlace}}}.AuditChanges(true, start, end)); n != 0 {
		t.Fatalf("a setting left as it was is no change: %d", n)
	}
	lin := Report{Items: []Item{{ID: idJournal, Status: StatusSet}, {ID: idRules, Status: StatusRemoved}}}
	got = lin.AuditChanges(false, start, end)
	if len(got) != 2 || got[0].Kind != agentproto.ChangeAuditRules {
		t.Fatalf("%+v", got)
	}
	if n := len(lin.AuditChanges(true, start, end)); n != 0 {
		t.Fatalf("linux items on windows: %d", n)
	}
}
