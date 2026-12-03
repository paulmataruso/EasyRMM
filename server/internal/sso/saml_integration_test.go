//go:build integration

package sso_test

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"encoding/xml"
	"errors"
	"html"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/crewjam/saml"
	"github.com/crewjam/saml/samlsp"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/sso"
)

// idp is a SAML identity provider the tests sign in through: the library's own, signing with a key of its own.
type idp struct {
	t       *testing.T
	p       *saml.IdentityProvider
	cert    *x509.Certificate
	session *saml.Session
	server  *httptest.Server
	sp      *saml.EntityDescriptor
	ssoURL  string
}

type fixedSession struct{ i *idp }

func (f fixedSession) GetSession(http.ResponseWriter, *http.Request, *saml.IdpAuthnRequest) *saml.Session {
	return f.i.session
}

type onlySP struct{ i *idp }

func (o onlySP) GetServiceProvider(_ *http.Request, id string) (*saml.EntityDescriptor, error) {
	if o.i.sp == nil || o.i.sp.EntityID != id {
		return nil, errors.New("unknown service provider")
	}
	return o.i.sp, nil
}

func newCert(t *testing.T, notBefore, notAfter time.Time) (*ecdsa.PrivateKey, *x509.Certificate) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: "idp.test"},
		NotBefore: notBefore, NotAfter: notAfter, KeyUsage: x509.KeyUsageDigitalSignature}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	c, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return key, c
}

func newIDP(t *testing.T, e *env) *idp {
	t.Helper()
	key, cert := newCert(t, time.Now().Add(-time.Hour), time.Now().Add(24*time.Hour))
	i := &idp{t: t, cert: cert}
	meta := func() *url.URL { u, _ := url.Parse(i.server.URL + "/metadata"); return u }
	sso := func() *url.URL { u, _ := url.Parse("https://idp.test/sso"); return u }
	i.ssoURL = "https://idp.test/sso"
	i.p = &saml.IdentityProvider{Key: key, Signer: key, Certificate: cert, SSOURL: *sso(),
		ServiceProviderProvider: onlySP{i}, SessionProvider: fixedSession{i}}
	// The metadata document the console's "read it for me" button fetches, over TLS this test trusts.
	mux := http.NewServeMux()
	mux.HandleFunc("/metadata", func(w http.ResponseWriter, _ *http.Request) {
		i.p.MetadataURL = *meta()
		out, _ := xml.Marshal(i.p.Metadata())
		_, _ = w.Write(out)
	})
	mux.HandleFunc("/nometa", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`<EntityDescriptor xmlns="urn:oasis:names:tc:SAML:2.0:metadata" entityID="x"/>`))
	})
	mux.HandleFunc("/garbage", func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("not xml")) })
	mux.HandleFunc("/sso", func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("sign in")) })
	mux.HandleFunc("/broken", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusInternalServerError) })
	i.server = httptest.NewTLSServer(mux)
	t.Cleanup(i.server.Close)
	e.svc.SetClient(i.server.Client())
	// The service provider's metadata, as an identity provider reads it from EasyRMM.
	raw, err := e.svc.SAMLMetadata()
	if err != nil {
		t.Fatal(err)
	}
	if i.sp, err = samlsp.ParseMetadata(raw); err != nil {
		t.Fatal(err)
	}
	return i
}

var formField = regexp.MustCompile(`name="(SAMLResponse|RelayState)" value="([^"]*)"`)

// respond is the identity provider answering an AuthnRequest the way a browser carries it: the form it POSTs to EasyRMM.
func (i *idp) respond(authnURL string, s *saml.Session) url.Values {
	i.t.Helper()
	i.session = s
	w := httptest.NewRecorder()
	i.p.ServeSSO(w, httptest.NewRequest(http.MethodGet, authnURL, nil))
	form := url.Values{}
	for _, m := range formField.FindAllStringSubmatch(w.Body.String(), -1) {
		form.Set(m[1], html.UnescapeString(m[2]))
	}
	if form.Get("SAMLResponse") == "" {
		i.t.Fatalf("the identity provider answered %d: %s", w.Code, w.Body)
	}
	return form
}

func samlSession(email string, groups ...string) *saml.Session {
	s := &saml.Session{ID: uuid.NewString(), CreateTime: time.Now(), ExpireTime: time.Now().Add(time.Hour), Index: "1",
		NameID: email, UserEmail: email, UserName: "Test " + email}
	if len(groups) > 0 {
		at := saml.Attribute{Name: "groups"}
		for _, g := range groups {
			at.Values = append(at.Values, saml.AttributeValue{Type: "xs:string", Value: g})
		}
		s.CustomAttributes = []saml.Attribute{at}
	}
	return s
}

func (e *env) samlProviderInput(i *idp, mutate func(*sso.SAMLProviderInput)) sso.SAMLProviderInput {
	in := sso.SAMLProviderInput{Name: "Okta", EntityID: "https://idp.test/entity", SSOURL: i.ssoURL,
		Certificate: string(pemOf(i.cert)), AllowedDomains: []string{"sso.test"}, Enabled: true}
	if mutate != nil {
		mutate(&in)
	}
	return in
}

func pemOf(c *x509.Certificate) []byte {
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.Raw})
}

func (e *env) samlProvider(i *idp, mutate func(*sso.SAMLProviderInput)) sso.SAMLProvider {
	e.t.Helper()
	in := e.samlProviderInput(i, mutate)
	// The entity ID is what the identity provider signs as.
	in.EntityID = i.entityID()
	p, err := e.svc.CreateSAMLProvider(context.Background(), e.admin, in)
	if err != nil {
		e.t.Fatalf("creating the SAML provider: %v", err)
	}
	return p
}

func (i *idp) entityID() string {
	u, _ := url.Parse(i.server.URL + "/metadata")
	i.p.MetadataURL = *u
	return u.String()
}

// samlSignIn starts a sign-in, has the identity provider answer, and posts the answer to the callback.
func (e *env) samlSignIn(i *idp, providerID uuid.UUID, s *saml.Session, tamper func(url.Values)) (*sso.Result, error) {
	e.t.Helper()
	redirect, sealed, err := e.svc.StartSAML(context.Background(), providerID, "/devices")
	if err != nil {
		e.t.Fatalf("start: %v", err)
	}
	form := i.respond(redirect, s)
	if tamper != nil {
		tamper(form)
	}
	req := httptest.NewRequest(http.MethodPost, e.svc.SAMLACSURL(), strings.NewReader(form.Encode()))
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	if err := req.ParseForm(); err != nil {
		e.t.Fatal(err)
	}
	return e.svc.SAMLCallback(context.Background(), sso.SAMLCallbackInput{Sealed: sealed, Request: req}, e.meta)
}

func TestSAMLProviders(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	i := newIDP(t, e)
	org := uuid.New()
	e.exec(`INSERT INTO organizations (id, name) VALUES ($1, 'Acme')`, org)

	// What the console's "read the metadata" button gets.
	md, err := e.svc.FetchIDPMetadata(ctx, i.server.URL+"/metadata")
	if err != nil || md.EntityID != i.entityID() || md.SSOURL != "https://idp.test/sso" || !strings.Contains(md.Certificate, "BEGIN CERTIFICATE") {
		t.Fatalf("metadata: %+v, %v", md, err)
	}
	for _, tc := range []struct{ name, url string }{
		{"not https", "http://idp.test/metadata"}, {"no host", ""}, {"an unreachable server", "https://127.0.0.1:9/metadata"},
		{"an error page", i.server.URL + "/broken"}, {"not metadata", i.server.URL + "/garbage"}, {"no identity provider in it", i.server.URL + "/nometa"},
	} {
		if _, err := e.svc.FetchIDPMetadata(ctx, tc.url); !errors.Is(err, apperr.ErrInvalid) {
			t.Errorf("%s: %v", tc.name, err)
		}
	}

	// A provider made from its metadata URL alone.
	made, err := e.svc.CreateSAMLProvider(ctx, e.admin, sso.SAMLProviderInput{Name: "From metadata", MetadataURL: i.server.URL + "/metadata",
		AllowedDomains: []string{" SSO.test ", "", "sso.test"}, Enabled: true})
	if err != nil || made.EntityID != i.entityID() || made.SSOURL != i.ssoURL || len(made.AllowedDomains) != 1 || len(made.GroupMapping) != 0 {
		t.Fatalf("created from metadata: %+v, %v", made, err)
	}
	if _, err := e.svc.CreateSAMLProvider(ctx, e.admin, sso.SAMLProviderInput{Name: "Gone", MetadataURL: i.server.URL + "/broken", AllowedDomains: []string{"sso.test"}}); err == nil {
		t.Error("a metadata URL that answers with an error is accepted")
	}

	missing := uuid.New()
	tooMany := make([]sso.GroupRule, sso.MaxGroupRules+1)
	for k := range tooMany {
		tooMany[k] = sso.GroupRule{Group: "g", Role: "super_admin"}
	}
	long := strings.Repeat("a", 513)
	for _, tc := range []struct {
		name   string
		mutate func(*sso.SAMLProviderInput)
		field  string
	}{
		{"no name", func(in *sso.SAMLProviderInput) { in.Name = " " }, "name"},
		{"a long name", func(in *sso.SAMLProviderInput) { in.Name = strings.Repeat("n", 65) }, "name"},
		{"no entity ID", func(in *sso.SAMLProviderInput) { in.EntityID = "" }, "entityId"},
		{"a sign-on URL that is not https", func(in *sso.SAMLProviderInput) { in.SSOURL = "http://idp.test/sso" }, "ssoUrl"},
		{"a sign-out URL that is not https", func(in *sso.SAMLProviderInput) { in.SLOURL = "ftp://idp.test/slo" }, "sloUrl"},
		{"a metadata URL that is not https", func(in *sso.SAMLProviderInput) { in.MetadataURL = "http://idp.test/m" }, "metadataUrl"},
		{"no certificate", func(in *sso.SAMLProviderInput) { in.Certificate = "" }, "certificate"},
		{"a certificate that is not base64", func(in *sso.SAMLProviderInput) { in.Certificate = "!!!" }, "certificate"},
		{"base64 that is not a certificate", func(in *sso.SAMLProviderInput) { in.Certificate = "AAAA" }, "certificate"},
		{"a key in place of a certificate", func(in *sso.SAMLProviderInput) {
			in.Certificate = "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n"
		}, "certificate"},
		{"PEM with nothing in it", func(in *sso.SAMLProviderInput) { in.Certificate = "-----BEGIN CERTIFICATE-----" }, "certificate"},
		{"a broken certificate", func(in *sso.SAMLProviderInput) {
			in.Certificate = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
		}, "certificate"},
		{"too many certificates", func(in *sso.SAMLProviderInput) { in.Certificate = strings.Repeat(in.Certificate, 6) }, "certificate"},
		{"a long attribute name", func(in *sso.SAMLProviderInput) { in.AttributeMapping.Email = long }, "attributeMapping"},
		{"no domains", func(in *sso.SAMLProviderInput) { in.AllowedDomains = nil }, "allowedDomains"},
		{"a domain that is not one", func(in *sso.SAMLProviderInput) { in.AllowedDomains = []string{"not a domain"} }, "allowedDomains"},
		{"a group rule without a group", func(in *sso.SAMLProviderInput) { in.GroupMapping = []sso.GroupRule{{Role: "super_admin"}} }, "groupMapping"},
		{"a group rule with a long group", func(in *sso.SAMLProviderInput) { in.GroupMapping = []sso.GroupRule{{Group: long, Role: "super_admin"}} }, "groupMapping"},
		{"a group rule with no such role", func(in *sso.SAMLProviderInput) { in.GroupMapping = []sso.GroupRule{{Group: "g", Role: "root"}} }, "groupMapping"},
		{"a role with no organization", func(in *sso.SAMLProviderInput) { in.GroupMapping = []sso.GroupRule{{Group: "g", Role: "technician"}} }, "groupMapping"},
		{"super administrator in an organization", func(in *sso.SAMLProviderInput) {
			in.GroupMapping = []sso.GroupRule{{Group: "g", Role: "super_admin", OrganizationID: &org}}
		}, "groupMapping"},
		{"too many group rules", func(in *sso.SAMLProviderInput) { in.GroupMapping = tooMany }, "groupMapping"},
		{"creating accounts without a rule", func(in *sso.SAMLProviderInput) { in.JITProvisioning = true }, "groupMapping"},
		{"requiring a provider that is off", func(in *sso.SAMLProviderInput) { in.RequireSSO, in.Enabled = true, false }, "requireSso"},
		{"an organization that is not there", func(in *sso.SAMLProviderInput) {
			in.GroupMapping = []sso.GroupRule{{Group: "g", Role: "technician", OrganizationID: &missing}}
		}, "groupMapping"},
		{"a name already taken", func(in *sso.SAMLProviderInput) { in.Name = "From metadata" }, "name"},
	} {
		in := e.samlProviderInput(i, tc.mutate)
		_, err := e.svc.CreateSAMLProvider(ctx, e.admin, in)
		var v *apperr.Error
		if !errors.As(err, &v) {
			t.Errorf("create with %s: %v", tc.name, err)
			continue
		}
		if _, ok := v.Fields[tc.field]; !ok {
			t.Errorf("create with %s: fields %v, want %s", tc.name, v.Fields, tc.field)
		}
	}

	// Listing, changing, testing and deleting.
	p := e.samlProvider(i, func(in *sso.SAMLProviderInput) {
		in.GroupMapping = []sso.GroupRule{{Group: " Admins ", Role: "org_admin", OrganizationID: &org}}
		in.JITProvisioning = true
		in.MetadataURL = i.server.URL + "/metadata"
	})
	if len(p.GroupMapping) != 1 || p.GroupMapping[0].Group != "Admins" {
		t.Fatalf("created: %+v", p)
	}
	list, err := e.svc.SAMLProviders(ctx)
	if err != nil || len(list) != 2 {
		t.Fatalf("list: %+v, %v", list, err)
	}
	if _, err := e.svc.UpdateSAMLProvider(ctx, e.admin, uuid.New(), e.samlProviderInput(i, nil)); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("updating one that is not there: %v", err)
	}
	if _, err := e.svc.UpdateSAMLProvider(ctx, e.admin, p.ID, e.samlProviderInput(i, func(in *sso.SAMLProviderInput) { in.Name = "" })); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("updating with no name: %v", err)
	}
	if _, err := e.svc.UpdateSAMLProvider(ctx, e.admin, p.ID, e.samlProviderInput(i, func(in *sso.SAMLProviderInput) { in.Name = "From metadata" })); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("updating to a name taken: %v", err)
	}
	if _, err := e.svc.UpdateSAMLProvider(ctx, e.admin, p.ID, e.samlProviderInput(i, func(in *sso.SAMLProviderInput) {
		in.GroupMapping = []sso.GroupRule{{Group: "g", Role: "technician", OrganizationID: &missing}}
	})); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("updating with an organization that is not there: %v", err)
	}
	renamed := e.samlProviderInput(i, func(in *sso.SAMLProviderInput) { in.Name = "Okta renamed"; in.TrustMFA = true })
	renamed.EntityID = p.EntityID
	up, err := e.svc.UpdateSAMLProvider(ctx, e.admin, p.ID, renamed)
	if err != nil || up.Name != "Okta renamed" || !up.TrustMFA {
		t.Fatalf("update: %+v, %v", up, err)
	}

	// The connection test: the certificate, the sign-on URL and the metadata.
	res, err := e.svc.TestSAMLProvider(ctx, up.ID)
	if err != nil || res.OK || len(res.Checks) != 2 {
		// The saved provider has no metadata URL after the update above, so two checks: the certificate and the URL
		// (idp.test does not resolve).
		t.Fatalf("test: %+v, %v", res, err)
	}
	e.exec(`UPDATE saml_providers SET sso_url = $2, metadata_url = $3 WHERE id = $1`, up.ID, i.server.URL+"/sso", i.server.URL+"/metadata")
	e.exec(`UPDATE saml_providers SET entity_id = $2 WHERE id = $1`, up.ID, i.entityID())
	e.exec(`UPDATE saml_providers SET certificate = (SELECT certificate FROM saml_providers WHERE id = $2) WHERE id = $1`, up.ID, made.ID)
	res, err = e.svc.TestSAMLProvider(ctx, up.ID)
	if err != nil || len(res.Checks) != 3 {
		t.Fatalf("test: %+v, %v", res, err)
	}
	for k, c := range res.Checks {
		// The sign-on URL moved to the metadata's own, so the saved one differs from it: only that check fails.
		if k == 2 && c.OK {
			t.Errorf("metadata that differs from the saved sign-on URL: %+v", c)
		}
		if k < 2 && !c.OK {
			t.Errorf("check %+v", c)
		}
	}
	e.exec(`UPDATE saml_providers SET sso_url = 'https://idp.test/sso' WHERE id = $1`, up.ID)
	if res, _ = e.svc.TestSAMLProvider(ctx, up.ID); !res.Checks[2].OK || res.Checks[2].Detail != "Matches what is saved." {
		t.Errorf("metadata that matches: %+v", res.Checks)
	}
	e.exec(`UPDATE saml_providers SET entity_id = 'https://other.test/entity' WHERE id = $1`, up.ID)
	if res, _ = e.svc.TestSAMLProvider(ctx, up.ID); res.Checks[2].OK || !strings.Contains(res.Checks[2].Detail, "different entity ID") {
		t.Errorf("metadata with another entity ID: %+v", res.Checks)
	}
	e.exec(`UPDATE saml_providers SET metadata_url = $2 WHERE id = $1`, up.ID, i.server.URL+"/broken")
	if res, _ = e.svc.TestSAMLProvider(ctx, up.ID); res.Checks[2].OK || res.Checks[2].Name != "Metadata" {
		t.Errorf("metadata that does not answer: %+v", res.Checks)
	}
	e.exec(`UPDATE saml_providers SET certificate = 'nonsense' WHERE id = $1`, up.ID)
	if res, _ = e.svc.TestSAMLProvider(ctx, up.ID); res.OK || res.Checks[0].OK {
		t.Errorf("a certificate that does not read: %+v", res.Checks)
	}
	_, old := newCert(t, time.Now().Add(-48*time.Hour), time.Now().Add(-24*time.Hour))
	e.exec(`UPDATE saml_providers SET certificate = $2 WHERE id = $1`, up.ID, string(pemOf(old)))
	if res, _ = e.svc.TestSAMLProvider(ctx, up.ID); res.Checks[0].OK || !strings.Contains(res.Checks[0].Detail, "Expired") {
		t.Errorf("an expired certificate: %+v", res.Checks)
	}
	if _, err := e.svc.TestSAMLProvider(ctx, uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("testing one that is not there: %v", err)
	}

	if err := e.svc.DeleteSAMLProvider(ctx, e.admin, up.ID); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.DeleteSAMLProvider(ctx, e.admin, up.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("deleting twice: %v", err)
	}
	if n := e.count(`SELECT count(*) FROM audit_log WHERE action IN ('sso.saml_provider_create', 'sso.saml_provider_update', 'sso.saml_provider_delete')`); n != 4 {
		t.Errorf("audit rows: %d", n)
	}
}

func TestSAMLSignIn(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	i := newIDP(t, e)
	org := uuid.New()
	e.exec(`INSERT INTO organizations (id, name) VALUES ($1, 'Acme')`, org)
	alex := e.user("alex@sso.test")
	p := e.samlProvider(i, func(in *sso.SAMLProviderInput) {
		in.GroupMapping = []sso.GroupRule{{Group: "Techs", Role: "technician", OrganizationID: &org}}
		in.JITProvisioning = true
	})

	e.run("the start step", func(e *env) {
		t := e.t
		redirect, sealed, err := e.svc.StartSAML(ctx, p.ID, "//evil.example")
		u, _ := url.Parse(redirect)
		if err != nil || sealed == "" || u.Host != "idp.test" || u.Query().Get("SAMLRequest") == "" || u.Query().Get("RelayState") == "" {
			t.Fatalf("start: %s %v", redirect, err)
		}
		if _, _, err := e.svc.StartSAML(ctx, uuid.New(), ""); failureCode(err) != sso.FailUnavailable {
			t.Errorf("a provider that is not there: %v", err)
		}
		off := e.samlProvider(i, func(in *sso.SAMLProviderInput) { in.Name = "Off"; in.Enabled = false })
		if _, _, err := e.svc.StartSAML(ctx, off.ID, ""); failureCode(err) != sso.FailUnavailable {
			t.Errorf("a provider that is off: %v", err)
		}
		e.exec(`UPDATE saml_providers SET certificate = 'nonsense' WHERE id = $1`, off.ID)
		e.exec(`UPDATE saml_providers SET enabled = true WHERE id = $1`, off.ID)
		if _, _, err := e.svc.StartSAML(ctx, off.ID, ""); failureCode(err) != sso.FailUnavailable {
			t.Errorf("a provider whose certificate does not read: %v", err)
		}
	})

	e.run("the first sign-in links the account by its email, the next by the subject", func(e *env) {
		t := e.t
		res, err := e.samlSignIn(i, p.ID, samlSession(ssoAlex), nil)
		if err != nil {
			t.Fatal(err)
		}
		if res.Session.UserID != alex || res.ReturnTo != "/devices" {
			t.Fatalf("result: %+v", res)
		}
		if n := e.count(`SELECT count(*) FROM saml_identities WHERE provider_id = $1 AND user_id = $2`, p.ID, alex); n != 1 {
			t.Fatalf("identities: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM audit_log WHERE action = 'auth.sso_link' AND details->>'protocol' = 'saml'`); n != 1 {
			t.Fatalf("link audits: %d", n)
		}
		// The identity holds when the email changes.
		e.exec(`UPDATE users SET email = 'renamed@sso.test' WHERE id = $1`, alex)
		if res, err = e.samlSignIn(i, p.ID, samlSession(ssoAlex), nil); err != nil || res.Session.UserID != alex {
			t.Fatalf("by subject: %+v, %v", res, err)
		}
		e.exec(`UPDATE users SET email = $2 WHERE id = $1`, alex, ssoAlex)
	})

	e.run("an account is made from a group rule", func(e *env) {
		t := e.t
		res, err := e.samlSignIn(i, p.ID, samlSession("newbie@sso.test", "techs"), nil)
		if err != nil {
			t.Fatal(err)
		}
		if n := e.count(`SELECT count(*) FROM role_assignments WHERE user_id = $1 AND role = 'technician' AND organization_id = $2`, res.Session.UserID, org); n != 1 {
			t.Fatalf("roles: %d", n)
		}
		if n := e.count(`SELECT count(*) FROM audit_log WHERE action = 'user.sso_provision'`); n != 1 {
			t.Fatalf("provision audits: %d", n)
		}
		// A person with no name in the assertion is called after the part of the address before the @.
		s := samlSession("plain@sso.test", "Techs")
		s.UserName = ""
		s.UserCommonName = ""
		if _, err := e.samlSignIn(i, p.ID, s, nil); err != nil {
			t.Fatal(err)
		}
		var name string
		_ = e.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT display_name FROM users WHERE email = 'plain@sso.test'`).Scan(&name)
		})
		if name == "" {
			t.Errorf("no display name")
		}
	})

	for _, tc := range []struct {
		name    string
		session *saml.Session
		tamper  func(url.Values)
		want    string
	}{
		{"an address from another domain", samlSession("eve@elsewhere.test"), nil, sso.FailDomain},
		{"nobody with that address and no group rule", samlSession("stranger@sso.test", "Nobody"), nil, sso.FailNoAccount},
		{"no address at all", &saml.Session{ID: "x", CreateTime: time.Now(), ExpireTime: time.Now().Add(time.Hour), Index: "1", NameID: "opaque-id"}, nil, sso.FailNoAccount},
		{"a relay state that is not this sign-in's", samlSession(ssoAlex), func(f url.Values) { f.Set("RelayState", "other") }, sso.FailExpired},
		{"an artifact", samlSession(ssoAlex), func(f url.Values) { f.Set("SAMLart", "x") }, sso.FailProvider},
		{"a response that is not one", samlSession(ssoAlex), func(f url.Values) { f.Set("SAMLResponse", "AAAA") }, sso.FailProvider},
		{"no response", samlSession(ssoAlex), func(f url.Values) { f.Del("SAMLResponse") }, sso.FailProvider},
	} {
		e.run(tc.name, func(e *env) {
			if _, err := e.samlSignIn(i, p.ID, tc.session, tc.tamper); failureCode(err) != tc.want {
				e.t.Errorf("got %v, want %s", err, tc.want)
			}
		})
	}

	e.run("a response signed by another key", func(e *env) {
		other := newIDP(t, e)
		other.p.Key, other.p.Signer = nil, nil
		key, cert := newCert(t, time.Now().Add(-time.Hour), time.Now().Add(time.Hour))
		other.p.Key, other.p.Signer, other.p.Certificate = key, key, cert
		// The provider this sign-in started with trusts the first identity provider's certificate only.
		redirect, sealed, err := e.svc.StartSAML(ctx, p.ID, "")
		if err != nil {
			e.t.Fatal(err)
		}
		form := other.respond(redirect, samlSession(ssoAlex))
		req := httptest.NewRequest(http.MethodPost, e.svc.SAMLACSURL(), strings.NewReader(form.Encode()))
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		_ = req.ParseForm()
		if _, err := e.svc.SAMLCallback(ctx, sso.SAMLCallbackInput{Sealed: sealed, Request: req}, e.meta); failureCode(err) != sso.FailProvider {
			e.t.Errorf("a forged response: %v", err)
		}
		if n := e.count(`SELECT count(*) FROM audit_log WHERE action = 'auth.login' AND outcome = 'failure' AND details->>'method' = 'saml'`); n == 0 {
			e.t.Error("a refused sign-in was not audited")
		}
	})

	e.run("a flow that is missing, sealed for something else, or too old", func(e *env) {
		t := e.t
		req := httptest.NewRequest(http.MethodPost, e.svc.SAMLACSURL(), strings.NewReader("RelayState=x"))
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		_ = req.ParseForm()
		for _, sealed := range []string{"", "not sealed"} {
			if _, err := e.svc.SAMLCallback(ctx, sso.SAMLCallbackInput{Sealed: sealed, Request: req}, e.meta); failureCode(err) != sso.FailExpired {
				t.Errorf("flow %q: %v", sealed, err)
			}
		}
		_, sealed, err := e.svc.StartSAML(ctx, p.ID, "")
		if err != nil {
			t.Fatal(err)
		}
		later := time.Now().Add(sso.FlowTTL + time.Minute)
		e.svc.SetClock(func() time.Time { return later })
		if _, err := e.svc.SAMLCallback(ctx, sso.SAMLCallbackInput{Sealed: sealed, Request: req}, e.meta); failureCode(err) != sso.FailExpired {
			t.Errorf("an old flow: %v", err)
		}
	})

	e.run("a provider turned off or deleted mid-sign-in", func(e *env) {
		t := e.t
		redirect, sealed, err := e.svc.StartSAML(ctx, p.ID, "")
		if err != nil {
			t.Fatal(err)
		}
		form := i.respond(redirect, samlSession(ssoAlex))
		req := httptest.NewRequest(http.MethodPost, e.svc.SAMLACSURL(), strings.NewReader(form.Encode()))
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		_ = req.ParseForm()
		e.exec(`UPDATE saml_providers SET enabled = false WHERE id = $1`, p.ID)
		if _, err := e.svc.SAMLCallback(ctx, sso.SAMLCallbackInput{Sealed: sealed, Request: req}, e.meta); failureCode(err) != sso.FailUnavailable {
			t.Errorf("a provider turned off: %v", err)
		}
		e.exec(`DELETE FROM saml_providers WHERE id = $1`, p.ID)
		if _, err := e.svc.SAMLCallback(ctx, sso.SAMLCallbackInput{Sealed: sealed, Request: req}, e.meta); failureCode(err) != sso.FailUnavailable {
			t.Errorf("a provider deleted: %v", err)
		}
	})

	e.run("an account linked to another identity at the provider", func(e *env) {
		t := e.t
		q := e.samlProvider(i, func(in *sso.SAMLProviderInput) { in.Name = "Second" })
		bob := e.user("bob@sso.test")
		if _, err := e.samlSignIn(i, q.ID, samlSession("bob@sso.test"), nil); err != nil {
			t.Fatal(err)
		}
		// The same account, signing in with a different subject at the same provider.
		s := samlSession("bob@sso.test")
		s.NameID = "a-different-subject"
		if _, err := e.samlSignIn(i, q.ID, s, nil); failureCode(err) != sso.FailLinkedOther {
			t.Errorf("a second identity for %s: %v", bob, err)
		}
	})

	e.run("a disabled account", func(e *env) {
		e.user("dana@sso.test")
		e.exec(`UPDATE users SET status = 'disabled' WHERE email = 'dana@sso.test'`)
		q := e.samlProvider(i, func(in *sso.SAMLProviderInput) { in.Name = "Third" })
		if _, err := e.samlSignIn(i, q.ID, samlSession("dana@sso.test"), nil); failureCode(err) != sso.FailNoAccount {
			e.t.Errorf("a disabled account: %v", err)
		}
	})
}

const ssoAlex = "alex@sso.test"
