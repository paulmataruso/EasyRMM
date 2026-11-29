package sso

import (
	"errors"
	"testing"

	"github.com/crewjam/saml"
	"github.com/google/uuid"
)

func TestIssuerProblem(t *testing.T) {
	for _, ok := range []string{"https://login.example.com", "https://login.example.com/v2.0", "http://localhost/dex", "http://127.0.0.1:5556/dex"} {
		if p := issuerProblem(ok); p != "" {
			t.Errorf("issuerProblem(%q) = %q, want empty", ok, p)
		}
	}
	for _, bad := range []string{"", "ftp://x", "http://external.example.com", "://bad", "not a url"} {
		if p := issuerProblem(bad); p == "" {
			t.Errorf("issuerProblem(%q) should fail", bad)
		}
	}
}

func TestHttpsProblem(t *testing.T) {
	if p := httpsProblem("https://idp.example.com/metadata"); p != "" {
		t.Errorf("httpsProblem(%q) = %q", "https://idp.example.com/metadata", p)
	}
	if p := httpsProblem("not-a-url"); p == "" {
		t.Fatal("httpsProblem(bad) should fail")
	}
}

func TestNormalizeDomain(t *testing.T) {
	tests := []struct {
		in   string
		want string
		ok   bool
	}{
		{"Example.COM", "example.com", true},
		{"@example.com", "example.com", true},
		{"  example.com  ", "example.com", true},
		{"a.b.c.d", "a.b.c.d", true},
		{"ab", "", false},
		{"", "", false},
		{".example.com", ".example.com", false},
		{"example.com.", "example.com.", false},
		{"ex..com", "ex..com", false},
		{"ex_ample.com", "ex_ample.com", false},
	}
	for _, tt := range tests {
		got, ok := normalizeDomain(tt.in)
		if ok != tt.ok {
			t.Errorf("normalizeDomain(%q) ok=%v, want %v", tt.in, ok, tt.ok)
		}
		if tt.ok && got != tt.want {
			t.Errorf("normalizeDomain(%q) = %q, want %q", tt.in, got, tt.want)
		}
	}
}

func TestDomainRune(t *testing.T) {
	for _, r := range []rune{'a', 'z', '0', '9', '-', '.'} {
		if !domainRune(r) {
			t.Errorf("domainRune(%c) = false", r)
		}
	}
	for _, r := range []rune{'A', '_', ' ', '@', '!'} {
		if domainRune(r) {
			t.Errorf("domainRune(%c) = true", r)
		}
	}
}

func TestSafeReturn(t *testing.T) {
	tests := []struct {
		in, want string
	}{
		{"/settings", "/settings"},
		{"/", "/"},
		{"", "/"},
		{"//evil.com", "/"},
		{"/\\evil", "/"},
		{"https://evil.com", "/"},
		{"/ok?q=1", "/ok?q=1"},
		{"/tab\there", "/"},
		{"/nl\nhere", "/"},
	}
	for _, tt := range tests {
		if got := SafeReturn(tt.in); got != tt.want {
			t.Errorf("SafeReturn(%q) = %q, want %q", tt.in, got, tt.want)
		}
	}
}

func TestClaimsVerified(t *testing.T) {
	for _, v := range []any{true, "true", "True", "TRUE"} {
		if !(claims{EmailVerified: v}).verified() {
			t.Errorf("claims{EmailVerified: %v}.verified() = false", v)
		}
	}
	for _, v := range []any{false, "false", nil, 1, ""} {
		if (claims{EmailVerified: v}).verified() {
			t.Errorf("claims{EmailVerified: %v}.verified() = true", v)
		}
	}
}

func TestFailure(t *testing.T) {
	inner := errors.New("boom")
	f := &Failure{Code: "expired", err: inner}
	if f.Error() != "sso: expired: boom" {
		t.Errorf("Error() = %q", f.Error())
	}
	if !errors.Is(f, inner) {
		t.Error("Unwrap mismatch")
	}
	f2 := &Failure{Code: "domain"}
	if f2.Error() != "sso: domain" {
		t.Errorf("Error() without inner = %q", f2.Error())
	}
	if f2.Unwrap() != nil {
		t.Error("Unwrap should be nil")
	}
	e := fail("test", inner)
	var got *Failure
	if !errors.As(e, &got) || got.Code != "test" {
		t.Errorf("fail: %v", e)
	}
}

func TestNormalizeEmail(t *testing.T) {
	if got := normalizeEmail("  Ada@Example.COM  "); got != "ada@example.com" {
		t.Errorf("normalizeEmail = %q", got)
	}
}

func TestContainsDomain(t *testing.T) {
	domains := []string{"example.com", "acme.org"}
	if !containsDomain(domains, "example.com") {
		t.Error("should match")
	}
	if containsDomain(domains, "evil.com") {
		t.Error("should not match")
	}
	if containsDomain(nil, "example.com") {
		t.Error("nil domains should not match")
	}
}

func TestCut(t *testing.T) {
	if got := cut("hello", 3); got != "hel" {
		t.Errorf("cut = %q", got)
	}
	if got := cut("hi", 10); got != "hi" {
		t.Errorf("cut = %q", got)
	}
}

func TestPick(t *testing.T) {
	attrs := map[string][]string{"email": {"a@b.com"}, "name": {"Alice"}}
	if v := pick(attrs, "email", nil); len(v) != 1 || v[0] != "a@b.com" {
		t.Errorf("pick configured = %v", v)
	}
	if v := pick(attrs, "", []string{"name"}); len(v) != 1 || v[0] != "Alice" {
		t.Errorf("pick candidates = %v", v)
	}
	if v := pick(attrs, "", []string{"missing"}); v != nil {
		t.Errorf("pick missing = %v", v)
	}
	if v := pick(attrs, "MISSING", nil); v != nil {
		t.Errorf("pick configured missing = %v", v)
	}
}

func TestAttributes(t *testing.T) {
	a := &saml.Assertion{
		AttributeStatements: []saml.AttributeStatement{{
			Attributes: []saml.Attribute{
				{Name: "Email", FriendlyName: "mail", Values: []saml.AttributeValue{{Value: "a@b.com"}, {Value: " "}}},
				{Name: "Groups", Values: []saml.AttributeValue{{Value: "g1"}, {Value: "g2"}}},
			},
		}},
	}
	m := attributes(a)
	if v := m["email"]; len(v) != 1 || v[0] != "a@b.com" {
		t.Errorf("email = %v", v)
	}
	if v := m["mail"]; len(v) != 1 || v[0] != "a@b.com" {
		t.Errorf("mail (friendly) = %v", v)
	}
	if v := m["groups"]; len(v) != 2 {
		t.Errorf("groups = %v", v)
	}
}

func TestSAMLDetails(t *testing.T) {
	in := SAMLProviderInput{Name: "Test IdP", EntityID: "https://idp.example.com"}
	d := samlDetails(in)
	if d["name"] != "Test IdP" || d["entityId"] != "https://idp.example.com" {
		t.Errorf("samlDetails = %v", d)
	}
}

func TestGrantsForEdgeCases(t *testing.T) {
	org := uuid.New()
	rules := []GroupRule{
		{Group: "Admins", Role: "super_admin"},
		{Group: "Admins", Role: "org_admin", OrganizationID: &org},
	}
	got := grantsFor(rules, []string{"admins", "Admins"})
	if len(got) != 2 {
		t.Fatalf("expected 2 grants, got %d: %+v", len(got), got)
	}
}

func TestSAMLRoles(t *testing.T) {
	if len(samlRoles) != 5 {
		t.Fatalf("samlRoles = %v", samlRoles)
	}
}

func TestParseIDPMetadataBad(t *testing.T) {
	if _, err := ParseIDPMetadata([]byte("not xml")); err == nil {
		t.Error("bad XML should fail")
	}
	if _, err := ParseIDPMetadata([]byte(`<EntityDescriptor xmlns="urn:oasis:names:tc:SAML:2.0:metadata" entityID="x"></EntityDescriptor>`)); err == nil {
		t.Error("no IDP descriptor should fail")
	}
}

func TestHttpsProblemVariants(t *testing.T) {
	if p := httpsProblem("http://insecure.example.com"); p == "" {
		t.Error("http should fail")
	}
	if p := httpsProblem("https://valid.example.com/metadata"); p != "" {
		t.Errorf("valid https = %q", p)
	}
	if p := httpsProblem(""); p == "" {
		t.Error("empty should fail")
	}
}

func TestIssuerProblemLoopback(t *testing.T) {
	if p := issuerProblem("http://localhost:8080/dex"); p != "" {
		t.Errorf("localhost = %q", p)
	}
	if p := issuerProblem("http://[::1]:8080/dex"); p != "" {
		t.Errorf("ipv6 loopback = %q", p)
	}
}

func TestNormalizeDomainEdgeCases(t *testing.T) {
	if _, ok := normalizeDomain("a-b.example.com"); !ok {
		t.Error("hyphen should be valid")
	}
	if _, ok := normalizeDomain("123.456"); !ok {
		t.Error("numeric should be valid")
	}
}

func TestExtractIdentityEdgeCases(t *testing.T) {
	long := make([]byte, 256)
	for i := range long {
		long[i] = 'a'
	}
	a := assertion(string(long), nil)
	if _, err := extractIdentity(a, AttributeMapping{}); err == nil {
		t.Fatal("long NameID should be refused")
	}
}
