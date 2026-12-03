package dns

import "testing"

// The D4 settings: forwarders, scavenging and zone transfers.
func TestServerSettingsGuards(t *testing.T) {
	ok := []struct{ action, p string }{
		{"dns.forwarders_set", `{"forwarders":"1.1.1.1, 8.8.8.8,2001:4860:4860::8888","useRootHint":false}`},
		{"dns.forwarders_set", `{}`}, // no list removes every forwarder
		{"dns.scavenging_set", `{"enabled":false}`},
		{"dns.scavenging_set", `{"enabled":true,"intervalHours":168,"refreshHours":168,"noRefreshHours":168}`},
		{"dns.zone_set_transfer", `{"zone":"example.com","transfer":"none","notify":"none"}`},
		{"dns.zone_set_transfer", `{"zone":"example.com","transfer":"listed","notify":"listed","servers":"192.0.2.5,192.0.2.6"}`},
	}
	for _, c := range ok {
		if err := run(t, c.action, c.p); err != nil {
			t.Errorf("%s %s: %v", c.action, c.p, err)
		}
	}
	bad := []struct{ action, p string }{
		{"dns.forwarders_set", `{"forwarders":"1.1.1.1,not-an-ip"}`},
		{"dns.forwarders_set", `{"forwarders":"1.1.1.1,1.1.1.1"}`},
		{"dns.forwarders_set", `{"forwarders":"1.1.1.1,1.1.1.2,1.1.1.3,1.1.1.4,1.1.1.5,1.1.1.6,1.1.1.7,1.1.1.8,1.1.1.9,1.1.1.10,1.1.1.11"}`},
		{"dns.scavenging_set", `{"enabled":true,"intervalHours":168}`},
		{"dns.scavenging_set", `{"enabled":true,"intervalHours":0,"refreshHours":1,"noRefreshHours":1}`},
		{"dns.zone_set_transfer", `{"zone":"example.com","transfer":"listed","notify":"none"}`},
		{"dns.zone_set_transfer", `{"zone":"example.com","transfer":"any","notify":"none"}`},
		{"dns.zone_set_transfer", `{"zone":"bad name","transfer":"none","notify":"none"}`},
	}
	for _, c := range bad {
		if err := run(t, c.action, c.p); err == nil {
			t.Errorf("%s accepted %s", c.action, c.p)
		}
	}
}
