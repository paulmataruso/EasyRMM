package hostwatchdog

import (
	"strings"
	"testing"
)

func TestValidateHeartbeatURL(t *testing.T) {
	for _, tc := range []struct {
		in   string
		ok   bool
		host string
	}{
		{"https://hc-ping.com/abc-123", true, "hc-ping.com"},
		{"  http://192.168.1.5:3001/api/push/xyz?status=up  ", true, "192.168.1.5:3001"},
		{"ftp://x.example/", false, ""},
		{"hc-ping.com/abc", false, ""},
		{"https:///path", false, ""},
		{"https://user:pw@hc-ping.com/abc", false, ""},
		{"https://example.com/" + strings.Repeat("a", 2000), false, ""},
	} {
		_, host, err := ValidateHeartbeatURL(tc.in)
		if (err == nil) != tc.ok || host != tc.host {
			t.Errorf("%q: host %q, error %v", tc.in, host, err)
		}
	}
}

func TestRedactAndClip(t *testing.T) {
	got := redact(`Get "https://hc-ping.com/secret-token": dial tcp: refused`)
	if strings.Contains(got, "secret-token") || !strings.Contains(got, "<address>") || !strings.Contains(got, "refused") {
		t.Errorf("%q", got)
	}
	if redact("plain") != "plain" {
		t.Error("changed a message with no address")
	}
	if got := clip(strings.Repeat("é", 20), 10); len([]rune(got)) != 10 || !strings.HasSuffix(got, "…") {
		t.Errorf("%q", got)
	}
}
