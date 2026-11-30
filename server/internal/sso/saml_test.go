package sso

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/pem"
	"math/big"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/crewjam/saml"
	"github.com/google/uuid"
)

func testCert(t *testing.T) (derB64, pemText string) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "idp"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(der), string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
}

func assertion(nameID string, attrs map[string][]string) *saml.Assertion {
	a := &saml.Assertion{Subject: &saml.Subject{NameID: &saml.NameID{Value: nameID}}}
	st := saml.AttributeStatement{}
	for k, vs := range attrs {
		at := saml.Attribute{Name: k}
		for _, v := range vs {
			at.Values = append(at.Values, saml.AttributeValue{Value: v})
		}
		st.Attributes = append(st.Attributes, at)
	}
	a.AttributeStatements = []saml.AttributeStatement{st}
	return a
}

func TestExtractIdentityDefaultsAndMapping(t *testing.T) {
	a := assertion("abc-123", map[string][]string{
		"http://schemas.xmlsoap.org/ws/2005/05/identity/claims/emailaddress": {" Ada@Example.com "},
		"http://schemas.microsoft.com/identity/claims/displayname":           {"Ada L"},
		"http://schemas.microsoft.com/ws/2008/06/identity/claims/groups":     {"g1", "g2"},
		"custom_mail": {"other@example.com"},
	})
	id, err := extractIdentity(a, AttributeMapping{})
	if err != nil {
		t.Fatal(err)
	}
	if id.Subject != "abc-123" || id.Email != "ada@example.com" || id.Name != "Ada L" || len(id.Groups) != 2 {
		t.Fatalf("defaults: %+v", id)
	}
	id, _ = extractIdentity(a, AttributeMapping{Email: "Custom_Mail"})
	if id.Email != "other@example.com" {
		t.Fatalf("mapped email: %q", id.Email)
	}
	// A NameID that is an email stands in when no attribute carries one.
	id, _ = extractIdentity(assertion("Bob@Example.com", nil), AttributeMapping{})
	if id.Email != "bob@example.com" {
		t.Fatalf("nameid email: %q", id.Email)
	}
	if _, err := extractIdentity(&saml.Assertion{}, AttributeMapping{}); err == nil {
		t.Fatal("an assertion without a NameID must be refused")
	}
}

func TestGrantsFor(t *testing.T) {
	org := uuid.New()
	rules := []GroupRule{{Group: "Admins", Role: "super_admin"}, {Group: "techs", Role: "technician", OrganizationID: &org}, {Group: "none", Role: "read_only", OrganizationID: &org}}
	got := grantsFor(rules, []string{"admins", "TECHS", "techs"})
	if len(got) != 2 || got[0].Role != "super_admin" || got[1].Role != "technician" {
		t.Fatalf("grants: %+v", got)
	}
	if len(grantsFor(rules, nil)) != 0 {
		t.Fatal("no groups, no roles")
	}
}

func TestNormalizeCertificates(t *testing.T) {
	b64, pemText := testCert(t)
	for name, in := range map[string]string{"bare base64": b64, "pem": pemText, "wrapped": b64[:20] + "\n" + b64[20:]} {
		out, certs, err := normalizeCertificates(in)
		if err != nil || len(certs) != 1 || !strings.Contains(out, "BEGIN CERTIFICATE") {
			t.Fatalf("%s: %v", name, err)
		}
	}
	for _, bad := range []string{"", "not a cert!", "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----"} {
		if _, _, err := normalizeCertificates(bad); err == nil {
			t.Fatalf("%q should fail", bad)
		}
	}
}

func TestParseIDPMetadata(t *testing.T) {
	b64, _ := testCert(t)
	xml := `<EntityDescriptor xmlns="urn:oasis:names:tc:SAML:2.0:metadata" entityID="https://idp.example.com/e">
 <IDPSSODescriptor protocolSupportEnumeration="urn:oasis:names:tc:SAML:2.0:protocol">
  <KeyDescriptor use="signing"><KeyInfo xmlns="http://www.w3.org/2000/09/xmldsig#"><X509Data><X509Certificate>` + b64 + `</X509Certificate></X509Data></KeyInfo></KeyDescriptor>
  <SingleLogoutService Binding="urn:oasis:names:tc:SAML:2.0:bindings:HTTP-Redirect" Location="https://idp.example.com/slo"/>
  <SingleSignOnService Binding="urn:oasis:names:tc:SAML:2.0:bindings:HTTP-POST" Location="https://idp.example.com/post"/>
  <SingleSignOnService Binding="urn:oasis:names:tc:SAML:2.0:bindings:HTTP-Redirect" Location="https://idp.example.com/sso"/>
 </IDPSSODescriptor></EntityDescriptor>`
	md, err := ParseIDPMetadata([]byte(xml))
	if err != nil {
		t.Fatal(err)
	}
	if md.EntityID != "https://idp.example.com/e" || md.SSOURL != "https://idp.example.com/sso" || md.SLOURL != "https://idp.example.com/slo" ||
		!strings.Contains(md.Certificate, "BEGIN CERTIFICATE") {
		t.Fatalf("%+v", md)
	}
	if _, err := ParseIDPMetadata([]byte("<nope/>")); err == nil {
		t.Fatal("non-metadata must fail")
	}
}

func TestSAMLMetadataAndStart(t *testing.T) {
	pub, _ := url.Parse("https://rmm.example.com")
	s := &Service{public: pub}
	data, err := s.SAMLMetadata()
	if err != nil {
		t.Fatal(err)
	}
	x := string(data)
	for _, want := range []string{`entityID="https://rmm.example.com/api/v1/auth/saml/metadata"`, "https://rmm.example.com/api/v1/auth/saml/acs", "AssertionConsumerService"} {
		if !strings.Contains(x, want) {
			t.Fatalf("metadata lacks %q:\n%s", want, x)
		}
	}
	b64, _ := testCert(t)
	_, pemText := testCert(t)
	_ = b64
	p := &samlRow{SAMLProvider: SAMLProvider{ID: uuid.New(), EntityID: "https://idp.example.com/e", SSOURL: "https://idp.example.com/sso", Certificate: pemText}}
	sp, err := s.samlSP(p)
	if err != nil {
		t.Fatal(err)
	}
	req, err := sp.MakeAuthenticationRequest(p.SSOURL, saml.HTTPRedirectBinding, saml.HTTPPostBinding)
	if err != nil {
		t.Fatal(err)
	}
	u, err := req.Redirect("state", sp)
	if err != nil || !strings.HasPrefix(u.String(), "https://idp.example.com/sso?") || u.Query().Get("RelayState") != "state" || req.ID == "" {
		t.Fatalf("redirect %v %v", u, err)
	}
}
