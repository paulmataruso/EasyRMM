package secedit

import (
	"strings"
	"testing"
)

func TestEventLogSettingsRoundTrip(t *testing.T) {
	f, _ := ParseINF([]byte("[Unicode]\r\nUnicode=yes\r\n[System Log]\r\nMaximumLogSize = 16384\r\nAuditLogRetentionPeriod = 0\r\n[Version]\r\nsignature=\"$CHICAGO$\"\r\n"))
	if v, _ := f.Value(mustLookup(t, "EventLogSystemMaximumLogSize")); v != 16384 {
		t.Fatalf("read size: %v", v)
	}
	if v, ok := f.Value(mustLookup(t, "EventLogSecurityMaximumLogSize")); ok {
		t.Fatalf("absent reads as %v", v)
	}
	err := Apply(f, []Op{
		{ID: "EventLogSecurityMaximumLogSize", Value: float64(196608)},
		{ID: "EventLogSecurityRetention", Value: float64(1)},
		{ID: "EventLogSecurityRetentionDays", Value: float64(90)},
		{ID: "EventLogSecurityRestrictGuest", Value: float64(1)},
		{ID: "EventLogApplicationMaximumLogSize", Value: float64(32768)},
		{ID: "EventLogSystemRetention", Remove: true},
	})
	if err != nil {
		t.Fatal(err)
	}
	g, err := ParseINF(f.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string]any{
		"EventLogSystemMaximumLogSize": 16384, "EventLogSecurityMaximumLogSize": 196608, "EventLogSecurityRetention": 1,
		"EventLogSecurityRetentionDays": 90, "EventLogSecurityRestrictGuest": 1, "EventLogApplicationMaximumLogSize": 32768,
	} {
		if v, ok := g.Value(mustLookup(t, id)); !ok || v != want {
			t.Errorf("%s = %v, want %v", id, v, want)
		}
	}
	if _, ok := g.Get("System Log", "AuditLogRetentionPeriod"); ok {
		t.Error("a removed setting is still there")
	}
	if v, _ := g.Get("Security Log", "RestrictGuestAccess"); v != "1" {
		t.Errorf("section placement: %q", v)
	}
}

func TestEventLogValidation(t *testing.T) {
	for name, op := range map[string]Op{
		"size not a multiple of 64": {ID: "EventLogSystemMaximumLogSize", Value: float64(100)},
		"size too small":            {ID: "EventLogSystemMaximumLogSize", Value: float64(0)},
		"size too large":            {ID: "EventLogSystemMaximumLogSize", Value: float64(4194304)},
		"retention method unknown":  {ID: "EventLogSystemRetention", Value: float64(3)},
		"days zero":                 {ID: "EventLogSystemRetentionDays", Value: float64(0)},
		"days too many":             {ID: "EventLogSystemRetentionDays", Value: float64(366)},
		"guest not 0 or 1":          {ID: "EventLogSystemRestrictGuest", Value: float64(2)},
	} {
		f, _ := ParseINF(sample())
		before := f.Text()
		if err := Apply(f, []Op{op}); err == nil {
			t.Errorf("%s: accepted", name)
		}
		if f.Text() != before {
			t.Errorf("%s: changed the file", name)
		}
	}
	f, _ := ParseINF(sample())
	if err := Apply(f, []Op{{ID: "EventLogSystemRetention", Value: float64(1)}}); err == nil || !strings.Contains(err.Error(), "number of days") {
		t.Errorf("by-days without days: %v", err)
	}
	if err := Apply(f, []Op{{ID: "EventLogSystemRetention", Value: float64(1)}, {ID: "EventLogSystemRetentionDays", Value: float64(7)}}); err != nil {
		t.Errorf("by-days with days: %v", err)
	}
}
