package quickassist

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/agent/client"
)

func TestResolveBanner(t *testing.T) {
	acme := &Env{Res: &client.QAEnrollResult{Organization: "Acme"}}

	// The default template names the support organization.
	if got := resolveBanner(acme); got != "Acme support is controlling this computer" {
		t.Fatalf("default banner: %q", got)
	}
	// %technician% is the support organization; %company% is its bare name.
	if got := resolveBanner(&Env{Res: acme.Res, Banner: "%technician%"}); got != "Acme support" {
		t.Fatalf("technician var: %q", got)
	}
	if got := resolveBanner(&Env{Res: acme.Res, Banner: "%company%"}); got != "Acme" {
		t.Fatalf("company var: %q", got)
	}
	// Without an organization the default support label stands in.
	if got := resolveBanner(&Env{Banner: "%technician%"}); got != "Remote support" {
		t.Fatalf("no org: %q", got)
	}
	// An unknown %name% is left untouched, so a stray percent is never mangled.
	if got := resolveBanner(&Env{Res: acme.Res, Banner: "%bogus% here"}); got != "%bogus% here" {
		t.Fatalf("unknown var: %q", got)
	}
	// %user% and %computer% are filled with something non-empty.
	got := resolveBanner(&Env{Res: acme.Res, Banner: "%username% on %computer%"})
	if strings.Contains(got, "%") || got == " on " {
		t.Fatalf("user/computer not filled: %q", got)
	}
}
