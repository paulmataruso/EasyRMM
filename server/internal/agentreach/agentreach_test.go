package agentreach

import (
	"context"
	"net/netip"
	"net/url"
	"testing"
)

func mustURL(s string) *url.URL {
	u, err := url.Parse(s)
	if err != nil {
		panic(err)
	}
	return u
}

func TestFromURLs(t *testing.T) {
	got := FromURLs(mustURL("https://RMM.example.com"), mustURL("https://mesh.example.com:4443"), mustURL("https://rmm.example.com:443"), nil)
	if len(got) != 2 || got[0].String() != "rmm.example.com:443" || got[1].String() != "mesh.example.com:4443" {
		t.Fatalf("%v", got)
	}
	if p := Ports(got); len(p) != 2 || p[0] != 443 || p[1] != 4443 {
		t.Fatalf("ports %v", p)
	}
	if v6 := FromURLs(mustURL("https://[2001:db8::1]:8443")); v6[0].String() != "[2001:db8::1]:8443" {
		t.Fatalf("%v", v6)
	}
}

func TestAddresses(t *testing.T) {
	old := Lookup
	defer func() { Lookup = old }()
	Lookup = func(_ context.Context, h string) ([]string, error) {
		if h == "rmm.example.com" {
			return []string{"203.0.113.10", "2001:db8::10"}, nil
		}
		return nil, context.DeadlineExceeded
	}
	got := Addresses([]Endpoint{{"rmm.example.com", 443}, {"192.0.2.7", 443}, {"gone.example.com", 443}})
	if len(got) != 3 {
		t.Fatalf("%v", got)
	}
}

func TestAddressListContains(t *testing.T) {
	srv := []netip.Addr{netip.MustParseAddr("203.0.113.10")}
	for list, want := range map[string]bool{
		"": true, "Any": true, "*": true, "203.0.113.10": true, "203.0.113.0/24": true, "10.0.0.0/8": false,
		"198.51.100.1, 203.0.113.9-203.0.113.11": true, "203.0.113.11-203.0.113.20": false, "2001:db8::/32": false,
	} {
		if got := AddressListContains(list, srv, false); got != want {
			t.Errorf("%q: got %v", list, got)
		}
	}
	if AddressListContains("Internet", srv, false) || !AddressListContains("Internet", srv, true) {
		t.Error("a Windows keyword is wide only when asked")
	}
}

func TestPortListContains(t *testing.T) {
	for list, want := range map[string]bool{
		"": true, "Any": true, "443": true, "80,443": true, "400-500": true, "8000-8100": false, "80, 8443": false, "x": false,
	} {
		if got := PortListContains(list, 443); got != want {
			t.Errorf("%q: got %v", list, got)
		}
	}
}
