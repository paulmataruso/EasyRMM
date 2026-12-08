package app

import (
	"context"
	"testing"
)

// The Remote Desktop app's files name the server by its primary console name; an address or no name is a refusal with its code.
func TestNativeGateway(t *testing.T) {
	for _, c := range []struct{ primary, name, refusal string }{
		{"rmm.example.org", "rmm.example.org", ""},
		{"", "", "gateway_name_missing"},
		{"203.0.113.7", "", "ip_only"},
		{"[2001:db8::1]", "", "ip_only"},
		{"2001:db8::1", "", "ip_only"},
	} {
		name, refusal := nativeGateway(func() string { return c.primary })(context.Background())
		if name != c.name || refusal != c.refusal {
			t.Errorf("%q: got %q, %q; want %q, %q", c.primary, name, refusal, c.name, c.refusal)
		}
	}
}
