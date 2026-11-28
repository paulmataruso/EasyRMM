package reportsched

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/reports"
	"github.com/paulmataruso/easyrmm/server/internal/schedule"
)

func sample() *reports.Report {
	return &reports.Report{
		Name: "devices", Title: "Devices", GeneratedAt: time.Date(2026, 11, 28, 6, 0, 0, 0, time.UTC),
		Columns: []reports.Column{{Key: "n", Label: "Name", Type: reports.TypeText}, {Key: "d", Label: "Disk", Type: reports.TypePercent}},
		Rows:    [][]any{{"<b>=pc1</b>", 91.5}, {"pc2", nil}}, Total: 2,
	}
}

func TestMessageCSV(t *testing.T) {
	m, err := Message("Weekly", sample(), FormatCSV)
	if err != nil {
		t.Fatal(err)
	}
	if m.HTML != "" || len(m.Attachments) != 1 || m.Attachments[0].Name != "easyrmm-devices-2026-11-28.csv" {
		t.Fatalf("unexpected message: %+v", m)
	}
	if !strings.Contains(string(m.Attachments[0].Data), "Disk (%)") {
		t.Errorf("csv header missing: %q", m.Attachments[0].Data)
	}
}

func TestMessageHTMLEscapes(t *testing.T) {
	m, err := Message("Weekly", sample(), FormatHTML)
	if err != nil {
		t.Fatal(err)
	}
	if len(m.Attachments) != 0 || strings.Contains(m.HTML, "<b>=pc1") || !strings.Contains(m.HTML, "&lt;b&gt;=pc1") || !strings.Contains(m.HTML, "91.5%") {
		t.Errorf("html not escaped or incomplete: %s", m.HTML)
	}
}

func TestCheck(t *testing.T) {
	s := &Scheduler{now: time.Now}
	good := func() ScheduledInput {
		return ScheduledInput{OrganizationID: [16]byte{1}, Name: "n", ReportName: "devices", Recipients: []string{"a@example.com", "A@example.com"},
			Schedule: schedule.Schedule{Kind: schedule.KindDaily, At: "06:00"}}
	}
	in := good()
	if _, err := s.check(&in); err != nil || len(in.Recipients) != 1 || in.Format != FormatCSV {
		t.Fatalf("good input: %v %+v", err, in)
	}
	for name, mod := range map[string]func(*ScheduledInput){
		"report":    func(i *ScheduledInput) { i.ReportName = "nope" },
		"recipient": func(i *ScheduledInput) { i.Recipients = []string{"Bob <b@example.com>"} },
		"none":      func(i *ScheduledInput) { i.Recipients = nil },
		"format":    func(i *ScheduledInput) { i.Format = "pdf" },
		"time":      func(i *ScheduledInput) { i.Schedule.At = "25:00" },
	} {
		in := good()
		mod(&in)
		if _, err := s.check(&in); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}
