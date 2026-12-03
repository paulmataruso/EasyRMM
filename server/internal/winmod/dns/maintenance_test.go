package dns

import "testing"

func TestMaintenanceGuards(t *testing.T) {
	ok := []struct{ action, p string }{
		{"dns.zone_set_scope", `{"zone":"corp.example.com","scope":"forest"}`},
		{"dns.cache_clear", `{}`},
		{"dns.zone_reload", `{"zone":"example.com"}`},
		{"dns.service_restart", `{"device":"DC1"}`},
		{"dns.scavenging_run", `{"device":"DC1"}`},
	}
	for _, c := range ok {
		if err := run(t, c.action, c.p); err != nil {
			t.Errorf("%s %s: %v", c.action, c.p, err)
		}
	}
	if err := run(t, "dns.zone_set_scope", `{"zone":"corp.example.com","scope":"everyone"}`); err == nil {
		t.Error("an unknown scope was accepted")
	}
	if code(run(t, "dns.zone_set_scope", `{"zone":"ForestDnsZones.corp.example.com","scope":"domain"}`)) != "protected_zone" {
		t.Error("a protected zone's scope was not refused")
	}
}

func TestEventSnapshotAlerts(t *testing.T) {
	kinds := AlertKinds().Kinds
	eval := func(kind, data string) (holds, notApplicable bool) {
		for _, k := range kinds {
			if k.Name == kind {
				v, err := k.Eval([]byte(data), nil)
				if err != nil {
					t.Fatal(err)
				}
				return v.Holds, v.NotApplicable
			}
		}
		t.Fatalf("no kind %s", kind)
		return
	}
	if h, _ := eval(KindZoneDeleted, `{"windowHours":2,"available":true,"counts":{"513":1,"537":0}}`); !h {
		t.Error("a deleted zone did not hold")
	}
	if h, _ := eval(KindForwardersChanged, `{"windowHours":2,"available":true,"counts":{"513":1,"537":0}}`); h {
		t.Error("forwarders changed held on a zone deletion")
	}
	if _, na := eval(KindZoneDeleted, `{"windowHours":2,"available":false,"counts":{"513":0,"537":0}}`); !na {
		t.Error("an absent log was judged")
	}
}
