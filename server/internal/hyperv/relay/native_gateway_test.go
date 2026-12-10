package relay

import (
	"errors"
	"net/netip"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/rdgw"
)

// The relay's refusal is the gateway's, whole; anything else stays an error the gateway answers as internal.
func TestDeniedCarriesTheReason(t *testing.T) {
	var d *rdgw.Denied
	if err := denied(&NativeDenied{Reason: "used"}); !errors.As(err, &d) || d.Reason != "used" {
		t.Errorf("%v", err)
	}
	plain := errors.New("database down")
	if err := denied(plain); !errors.Is(err, plain) {
		t.Errorf("%v", err)
	}
	if denied(nil) != nil {
		t.Error("no error stays none")
	}
}

// The relay and the gateway budget one client the same way: an IPv4 address, an IPv6 /64.
func TestKeysAgree(t *testing.T) {
	for _, s := range []string{"203.0.113.9", "::ffff:203.0.113.9", "2001:db8:1:2:aaaa:bbbb:cccc:dddd", "2001:db8:1:2::1", "fe80::1"} {
		a := netip.MustParseAddr(s)
		if string(KeyFor(a)) != string(rdgw.KeyFor(a)) {
			t.Errorf("%s: relay %q gateway %q", s, KeyFor(a), rdgw.KeyFor(a))
		}
	}
}

func TestObserverSaturatedOnlyWhenWired(t *testing.T) {
	gatewayObserver{}.Saturated() // not wired: nothing happens
	called := 0
	gatewayObserver{saturated: func() { called++ }}.Saturated()
	if called != 1 {
		t.Error("the health notice was not raised")
	}
	gatewayObserver{}.Denied("k", "malformed")
	gatewayObserver{}.UnknownTokens("k", 3) // the broker audits these; the observer must not
}
