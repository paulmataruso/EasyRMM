package tlsdns

import (
	"context"
	"strings"
	"testing"
)

// TestRealProvidersFromStoredCredentials: what a stored credential builds, and what a damaged one refuses.
func TestRealProvidersFromStoredCredentials(t *testing.T) {
	s := New(Deps{})
	for _, tc := range []struct {
		name, provider, server, creds string
		wantResolvers                 int
		wantErr                       string
	}{
		{"rfc2136", ProviderRFC2136, "192.0.2.53:53", `{"keyName":"k.","keySecret":"c2VjcmV0","algorithm":"hmac-sha256."}`, 1, ""},
		{"rfc2136 with no server", ProviderRFC2136, "", `{"keyName":"k."}`, 0, "no server address"},
		{"rfc2136 with damaged credentials", ProviderRFC2136, "192.0.2.53:53", `{`, 0, "bad rfc2136"},
		{"cloudflare", ProviderCloudflare, "", `{"apiToken":"t"}`, 0, ""},
		{"cloudflare with damaged credentials", ProviderCloudflare, "", `[`, 0, "bad cloudflare"},
		{"a provider that is not known", "route53", "", `{}`, 0, "unknown provider"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, resolvers, err := s.provider(tc.provider, "example.com", tc.server, []byte(tc.creds))
			if tc.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("got %v, want an error that says %q", err, tc.wantErr)
				}
				return
			}
			if err != nil || p == nil || len(resolvers) != tc.wantResolvers {
				t.Fatalf("got %v %v %v", p, resolvers, err)
			}
		})
	}
	// A provider that cannot be built is no test failure of the credential, but an unknown reason.
	if r := s.test(context.Background(), "route53", "example.com", "", "", nil); r != ReasonUnknown {
		t.Errorf("test of an unknown provider: %q", r)
	}
}
