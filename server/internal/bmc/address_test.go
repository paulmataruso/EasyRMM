package bmc_test

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/bmc"
)

func TestAddress(t *testing.T) {
	for in, want := range map[string]string{
		"idrac.example.com": "idrac.example.com", " 10.0.0.5 ": "10.0.0.5", "10.0.0.5:8443": "10.0.0.5:8443",
		"[fe80::1]:443": "[fe80::1]:443", "fe80::1": "[fe80::1]", "bmc-01.lan.": "bmc-01.lan.",
	} {
		got, err := bmc.CleanAddress(in)
		if err != nil || got != want {
			t.Errorf("CleanAddress(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, in := range []string{"", "https://10.0.0.5", "10.0.0.5/redfish", "user@10.0.0.5", "10.0.0.5:0", "10.0.0.5:99999", "bad host", "-x.example.com", "a..b"} {
		if _, err := bmc.CleanAddress(in); err == nil {
			t.Errorf("CleanAddress(%q) was accepted", in)
		}
	}
}
