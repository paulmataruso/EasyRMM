package sso

import (
	"context"
	"crypto/subtle"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/crewjam/saml"
	"github.com/crewjam/saml/samlsp"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// SAML 2.0 single sign-on: EasyRMM is the service provider. One SP identity
// (entity ID, assertion consumer service) serves every identity provider;
// the sealed flow cookie says which provider a sign-in started with.
const (
	SAMLMetadataPath = "/api/v1/auth/saml/metadata"
	SAMLACSPath      = "/api/v1/auth/saml/acs"
	SAMLSLOPath      = "/api/v1/auth/saml/slo"
	// maxMetadataBytes bounds an identity provider's metadata document.
	maxMetadataBytes = 1 << 20
)

// samlFlowAD binds sealed SAML flow cookies to their purpose.
var samlFlowAD = []byte("easyrmm:saml:flow:v1")

// AttributeMapping names the assertion attributes EasyRMM reads. An empty
// name means the usual ones are tried (see candidates).
type AttributeMapping struct {
	Email  string `json:"email"`
	Name   string `json:"name"`
	Groups string `json:"groups"`
}

// GroupRule gives people in a provider's group a role. Roles other than
// super_admin are held in an organization.
type GroupRule struct {
	Group          string     `json:"group"`
	Role           string     `json:"role"`
	OrganizationID *uuid.UUID `json:"organizationId,omitempty"`
}

var samlRoles = []string{"super_admin", "org_admin", "site_admin", "technician", "read_only"}

// MaxGroupRules is how many group rules a provider may have.
const MaxGroupRules = 100

// SAMLProvider is a SAML identity provider as administrators see it.
type SAMLProvider struct {
	ID               uuid.UUID        `json:"id"`
	Name             string           `json:"name"`
	MetadataURL      string           `json:"metadataUrl"`
	EntityID         string           `json:"entityId"`
	SSOURL           string           `json:"ssoUrl"`
	SLOURL           string           `json:"sloUrl"`
	Certificate      string           `json:"certificate"`
	AttributeMapping AttributeMapping `json:"attributeMapping"`
	GroupMapping     []GroupRule      `json:"groupMapping"`
	AllowedDomains   []string         `json:"allowedDomains"`
	JITProvisioning  bool             `json:"jitProvisioning"`
	RequireSSO       bool             `json:"requireSso"`
	TrustMFA         bool             `json:"trustMfa"`
	Enabled          bool             `json:"enabled"`
	CreatedAt        time.Time        `json:"createdAt"`
	UpdatedAt        time.Time        `json:"updatedAt"`
}

// SAMLProviderInput creates or changes a provider. With a MetadataURL and
// no entity ID, sign-on URL or certificate, those are read from the
// metadata.
type SAMLProviderInput struct {
	Name             string           `json:"name"`
	MetadataURL      string           `json:"metadataUrl"`
	EntityID         string           `json:"entityId"`
	SSOURL           string           `json:"ssoUrl"`
	SLOURL           string           `json:"sloUrl"`
	Certificate      string           `json:"certificate"`
	AttributeMapping AttributeMapping `json:"attributeMapping"`
	GroupMapping     []GroupRule      `json:"groupMapping"`
	AllowedDomains   []string         `json:"allowedDomains"`
	JITProvisioning  bool             `json:"jitProvisioning"`
	RequireSSO       bool             `json:"requireSso"`
	TrustMFA         bool             `json:"trustMfa"`
	Enabled          bool             `json:"enabled"`
}

// IDPMetadata is what an identity provider's metadata says EasyRMM needs.
type IDPMetadata struct {
	EntityID    string `json:"entityId"`
	SSOURL      string `json:"ssoUrl"`
	SLOURL      string `json:"sloUrl"`
	Certificate string `json:"certificate"`
}

// SAMLCheck is one line of a connection test.
type SAMLCheck struct {
	Name   string `json:"name"`
	OK     bool   `json:"ok"`
	Detail string `json:"detail"`
}

// SAMLTestResult is the outcome of testing a provider's connection.
type SAMLTestResult struct {
	OK     bool        `json:"ok"`
	Checks []SAMLCheck `json:"checks"`
}

// SAMLEntityID is the service provider's entity ID, and where its metadata
// is: administrators give it to every identity provider.
func (s *Service) SAMLEntityID() string { return s.SAMLEntityIDAt(s.Primary()) }

// SAMLEntityIDAt is the entity ID at one console name: each name has its own,
// which the identity provider is given for that name (ADR-0061).
func (s *Service) SAMLEntityIDAt(origin string) string { return samlURLAt(origin, SAMLMetadataPath) }

// SAMLACSURL is the assertion consumer service URL.
func (s *Service) SAMLACSURL() string { return s.SAMLACSURLAt(s.Primary()) }

// SAMLACSURLAt is the assertion consumer service URL at one console name.
func (s *Service) SAMLACSURLAt(origin string) string { return samlURLAt(origin, SAMLACSPath) }

func samlURLAt(origin, p string) string { return strings.TrimSuffix(origin, "/") + p }

type samlRow struct {
	SAMLProvider
}

const samlColumns = `id, name, metadata_url, entity_id, sso_url, slo_url, certificate, attribute_mapping, group_mapping,
	allowed_domains, jit_provisioning, require_sso, trust_mfa, enabled, created_at, updated_at`

func scanSAML(row pgx.Row) (*samlRow, error) {
	var p samlRow
	var attr, groups []byte
	err := row.Scan(&p.ID, &p.Name, &p.MetadataURL, &p.EntityID, &p.SSOURL, &p.SLOURL, &p.Certificate, &attr, &groups,
		&p.AllowedDomains, &p.JITProvisioning, &p.RequireSSO, &p.TrustMFA, &p.Enabled, &p.CreatedAt, &p.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(attr, &p.AttributeMapping); err != nil {
		return nil, err
	}
	if err := json.Unmarshal(groups, &p.GroupMapping); err != nil {
		return nil, err
	}
	if p.GroupMapping == nil {
		p.GroupMapping = []GroupRule{}
	}
	return &p, nil
}

func (s *Service) loadSAML(ctx context.Context, id uuid.UUID) (*samlRow, error) {
	var p *samlRow
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) {
		p, err = scanSAML(tx.QueryRow(ctx, `SELECT `+samlColumns+` FROM saml_providers WHERE id = $1`, id))
		return err
	})
	return p, err
}

// SAMLProviders lists every SAML provider, for administrators.
func (s *Service) SAMLProviders(ctx context.Context) ([]SAMLProvider, error) {
	out := []SAMLProvider{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+samlColumns+` FROM saml_providers ORDER BY lower(name)`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			p, err := scanSAML(rows)
			if err != nil {
				return err
			}
			out = append(out, p.SAMLProvider)
		}
		return rows.Err()
	})
	return out, err
}

// FetchIDPMetadata reads an identity provider's metadata document, so
// administrators need not copy its entity ID, sign-on URL and certificate.
func (s *Service) FetchIDPMetadata(ctx context.Context, rawURL string) (*IDPMetadata, error) {
	rawURL = strings.TrimSpace(rawURL)
	if why := httpsProblem(rawURL); why != "" {
		return nil, apperr.Invalid("metadataUrl", why)
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, apperr.Invalid("metadataUrl", "Enter the metadata URL the identity provider gave you.")
	}
	resp, err := s.client.Do(req)
	if err != nil {
		return nil, apperr.Invalid("metadataUrl", "EasyRMM could not reach the metadata URL: "+err.Error())
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return nil, apperr.Invalid("metadataUrl", fmt.Sprintf("The metadata URL answered with HTTP %d.", resp.StatusCode))
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxMetadataBytes+1))
	if err != nil || len(data) > maxMetadataBytes {
		return nil, apperr.Invalid("metadataUrl", "The metadata could not be read or is too large.")
	}
	md, err := ParseIDPMetadata(data)
	if err != nil {
		return nil, apperr.Invalid("metadataUrl", err.Error())
	}
	return md, nil
}

// ParseIDPMetadata extracts the entity ID, sign-on and sign-out URLs
// (HTTP-Redirect binding preferred) and signing certificates.
func ParseIDPMetadata(data []byte) (*IDPMetadata, error) {
	ed, err := samlsp.ParseMetadata(data)
	if err != nil {
		return nil, fmt.Errorf("not valid SAML metadata: %w", err)
	}
	if len(ed.IDPSSODescriptors) == 0 {
		return nil, errors.New("the metadata describes no identity provider")
	}
	d := ed.IDPSSODescriptors[0]
	out := &IDPMetadata{EntityID: ed.EntityID}
	for _, binding := range []string{saml.HTTPRedirectBinding, saml.HTTPPostBinding} {
		for _, e := range d.SingleSignOnServices {
			if e.Binding == binding && out.SSOURL == "" {
				out.SSOURL = e.Location
			}
		}
		for _, e := range d.SingleLogoutServices {
			if e.Binding == binding && out.SLOURL == "" {
				out.SLOURL = e.Location
			}
		}
	}
	if out.SSOURL == "" {
		return nil, errors.New("the metadata has no single sign-on URL")
	}
	var certs []string
	for _, k := range d.KeyDescriptors {
		if k.Use != "" && k.Use != "signing" {
			continue
		}
		for _, c := range k.KeyInfo.X509Data.X509Certificates {
			b64 := strings.Join(strings.Fields(c.Data), "")
			if der, err := base64.StdEncoding.DecodeString(b64); err == nil {
				certs = append(certs, string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})))
			}
		}
	}
	if len(certs) == 0 {
		return nil, errors.New("the metadata has no signing certificate")
	}
	out.Certificate = strings.Join(certs, "")
	return out, nil
}

// httpsProblem says what is wrong with a URL EasyRMM will fetch or send
// people to, or "".
func httpsProblem(raw string) string {
	if why := issuerProblem(raw); why != "" {
		return "Enter an https:// URL."
	}
	return ""
}

// normalizeCertificates accepts one or more PEM certificates, or one bare
// base64 certificate as identity providers often show it, and returns PEM.
func normalizeCertificates(in string) (string, []*x509.Certificate, error) {
	in = strings.TrimSpace(in)
	if in == "" {
		return "", nil, errors.New("a signing certificate is required")
	}
	if !strings.Contains(in, "-----BEGIN") {
		der, err := base64.StdEncoding.DecodeString(strings.Join(strings.Fields(in), ""))
		if err != nil {
			return "", nil, errors.New("not a certificate: provide PEM (-----BEGIN CERTIFICATE-----) or base64")
		}
		in = string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	}
	var out strings.Builder
	var certs []*x509.Certificate
	rest := []byte(in)
	for {
		var b *pem.Block
		b, rest = pem.Decode(rest)
		if b == nil {
			break
		}
		if b.Type != "CERTIFICATE" {
			return "", nil, errors.New("only certificates belong here, not keys")
		}
		c, err := x509.ParseCertificate(b.Bytes)
		if err != nil {
			return "", nil, fmt.Errorf("not a valid certificate: %w", err)
		}
		certs = append(certs, c)
		out.Write(pem.EncodeToMemory(b))
	}
	if len(certs) == 0 {
		return "", nil, errors.New("no certificate found: provide PEM (-----BEGIN CERTIFICATE-----) or base64")
	}
	if len(certs) > 5 {
		return "", nil, errors.New("at most 5 certificates allowed")
	}
	return out.String(), certs, nil
}

func (s *Service) validateSAML(ctx context.Context, in *SAMLProviderInput) (apperr.Fields, error) {
	f := apperr.Fields{}
	in.Name, in.MetadataURL = strings.TrimSpace(in.Name), strings.TrimSpace(in.MetadataURL)
	in.EntityID, in.SSOURL, in.SLOURL = strings.TrimSpace(in.EntityID), strings.TrimSpace(in.SSOURL), strings.TrimSpace(in.SLOURL)
	n := utf8.RuneCountInString(in.Name)
	f.Check(n >= 1 && n <= 64, "name", "Enter a name of up to 64 characters, such as Okta or Entra ID.")
	if in.MetadataURL != "" && (in.EntityID == "" || in.SSOURL == "" || strings.TrimSpace(in.Certificate) == "") {
		md, err := s.FetchIDPMetadata(ctx, in.MetadataURL)
		if err != nil {
			return nil, err
		}
		if in.EntityID == "" {
			in.EntityID = md.EntityID
		}
		if in.SSOURL == "" {
			in.SSOURL = md.SSOURL
		}
		if in.SLOURL == "" {
			in.SLOURL = md.SLOURL
		}
		if strings.TrimSpace(in.Certificate) == "" {
			in.Certificate = md.Certificate
		}
	}
	if in.MetadataURL != "" {
		f.Check(httpsProblem(in.MetadataURL) == "", "metadataUrl", "Enter an https:// URL.")
	}
	f.Check(in.EntityID != "" && len(in.EntityID) <= 2048, "entityId", "Enter the identity provider's entity ID (issuer).")
	f.Check(httpsProblem(in.SSOURL) == "" && len(in.SSOURL) <= 2048, "ssoUrl", "Enter the identity provider's single sign-on URL, an https:// address.")
	f.Check(in.SLOURL == "" || (httpsProblem(in.SLOURL) == "" && len(in.SLOURL) <= 2048), "sloUrl", "Enter an https:// URL, or leave it empty.")
	pemCerts, _, err := normalizeCertificates(in.Certificate)
	if err != nil {
		f.Add("certificate", err.Error())
	}
	in.Certificate = pemCerts

	in.AttributeMapping = AttributeMapping{Email: strings.TrimSpace(in.AttributeMapping.Email),
		Name: strings.TrimSpace(in.AttributeMapping.Name), Groups: strings.TrimSpace(in.AttributeMapping.Groups)}
	for _, v := range []string{in.AttributeMapping.Email, in.AttributeMapping.Name, in.AttributeMapping.Groups} {
		if len(v) > 512 {
			f.Add("attributeMapping", "Use at most 512 characters for an attribute name.")
		}
	}

	domains := []string{}
	for _, d := range in.AllowedDomains {
		if strings.TrimSpace(d) == "" {
			continue
		}
		nd, ok := normalizeDomain(d)
		if !ok {
			f.Add("allowedDomains", fmt.Sprintf("%q is not an email domain, such as example.com.", strings.TrimSpace(d)))
			continue
		}
		if !slices.Contains(domains, nd) {
			domains = append(domains, nd)
		}
	}
	in.AllowedDomains = domains
	f.Check(len(domains) >= 1, "allowedDomains", "List at least one email domain whose people may sign in through this provider.")
	f.Check(len(domains) <= MaxDomains, "allowedDomains", fmt.Sprintf("List at most %d domains.", MaxDomains))

	f.Check(len(in.GroupMapping) <= MaxGroupRules, "groupMapping", fmt.Sprintf("Use at most %d group rules.", MaxGroupRules))
	rules := make([]GroupRule, 0, len(in.GroupMapping))
	for _, r := range in.GroupMapping {
		r.Group = strings.TrimSpace(r.Group)
		switch {
		case r.Group == "" || len(r.Group) > 512:
			f.Add("groupMapping", "Every rule needs a group name of up to 512 characters.")
		case !slices.Contains(samlRoles, r.Role):
			f.Add("groupMapping", fmt.Sprintf("%q is not a role.", r.Role))
		case (r.Role == "super_admin") != (r.OrganizationID == nil):
			f.Add("groupMapping", "Pick an organization for every role except super administrator, which has none.")
		default:
			rules = append(rules, r)
		}
	}
	in.GroupMapping = rules
	f.Check(!in.JITProvisioning || len(rules) > 0, "groupMapping", "Automatic account creation needs at least one group rule, so new accounts get a role.")
	f.Check(!in.RequireSSO || in.Enabled, "requireSso", "Turn the provider on before requiring it.")
	return f, nil
}

// checkGroupOrganizations makes sure the organizations group rules name exist.
func checkGroupOrganizations(ctx context.Context, tx pgx.Tx, rules []GroupRule) error {
	for _, r := range rules {
		if r.OrganizationID == nil {
			continue
		}
		var ok bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM organizations WHERE id = $1)`, *r.OrganizationID).Scan(&ok); err != nil {
			return err
		}
		if !ok {
			return apperr.Invalid("groupMapping", "A group rule names an organization that does not exist.")
		}
	}
	return nil
}

func samlDetails(in SAMLProviderInput) map[string]any {
	return map[string]any{"name": in.Name, "entityId": in.EntityID, "ssoUrl": in.SSOURL, "metadataUrl": in.MetadataURL,
		"allowedDomains": in.AllowedDomains, "groupRules": len(in.GroupMapping), "jitProvisioning": in.JITProvisioning,
		"requireSso": in.RequireSSO, "trustMfa": in.TrustMFA, "enabled": in.Enabled}
}

// CreateSAMLProvider adds a SAML provider.
func (s *Service) CreateSAMLProvider(ctx context.Context, actor audit.Actor, in SAMLProviderInput) (SAMLProvider, error) {
	f, err := s.validateSAML(ctx, &in)
	if err != nil {
		return SAMLProvider{}, err
	}
	if err := f.Err(); err != nil {
		return SAMLProvider{}, err
	}
	attr, _ := json.Marshal(in.AttributeMapping)
	groups, _ := json.Marshal(in.GroupMapping)
	id := uuid.New()
	var out *samlRow
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := checkGroupOrganizations(ctx, tx, in.GroupMapping); err != nil {
			return err
		}
		out, err = scanSAML(tx.QueryRow(ctx, `INSERT INTO saml_providers (id, name, metadata_url, entity_id, sso_url, slo_url, certificate,
				attribute_mapping, group_mapping, allowed_domains, jit_provisioning, require_sso, trust_mfa, enabled)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14) RETURNING `+samlColumns,
			id, in.Name, in.MetadataURL, in.EntityID, in.SSOURL, in.SLOURL, in.Certificate, attr, groups, in.AllowedDomains,
			in.JITProvisioning, in.RequireSSO, in.TrustMFA, in.Enabled))
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: actor, Action: "sso.saml_provider_create", TargetType: "saml_provider",
			TargetID: id.String(), Outcome: audit.Success, Details: samlDetails(in)})
	})
	if nameTaken(err) {
		return SAMLProvider{}, apperr.Invalid("name", "Another provider has this name.")
	}
	if err != nil {
		return SAMLProvider{}, err
	}
	return out.SAMLProvider, nil
}

// UpdateSAMLProvider changes a SAML provider.
func (s *Service) UpdateSAMLProvider(ctx context.Context, actor audit.Actor, id uuid.UUID, in SAMLProviderInput) (SAMLProvider, error) {
	if _, err := s.loadSAML(ctx, id); err != nil {
		return SAMLProvider{}, err
	}
	f, err := s.validateSAML(ctx, &in)
	if err != nil {
		return SAMLProvider{}, err
	}
	if err := f.Err(); err != nil {
		return SAMLProvider{}, err
	}
	attr, _ := json.Marshal(in.AttributeMapping)
	groups, _ := json.Marshal(in.GroupMapping)
	var out *samlRow
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := checkGroupOrganizations(ctx, tx, in.GroupMapping); err != nil {
			return err
		}
		out, err = scanSAML(tx.QueryRow(ctx, `UPDATE saml_providers SET name = $2, metadata_url = $3, entity_id = $4, sso_url = $5,
				slo_url = $6, certificate = $7, attribute_mapping = $8, group_mapping = $9, allowed_domains = $10, jit_provisioning = $11,
				require_sso = $12, trust_mfa = $13, enabled = $14, updated_at = now()
			WHERE id = $1 RETURNING `+samlColumns,
			id, in.Name, in.MetadataURL, in.EntityID, in.SSOURL, in.SLOURL, in.Certificate, attr, groups, in.AllowedDomains,
			in.JITProvisioning, in.RequireSSO, in.TrustMFA, in.Enabled))
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: actor, Action: "sso.saml_provider_update", TargetType: "saml_provider",
			TargetID: id.String(), Outcome: audit.Success, Details: samlDetails(in)})
	})
	if nameTaken(err) {
		return SAMLProvider{}, apperr.Invalid("name", "Another provider has this name.")
	}
	if err != nil {
		return SAMLProvider{}, err
	}
	return out.SAMLProvider, nil
}

// DeleteSAMLProvider removes a SAML provider and every identity linked
// through it.
func (s *Service) DeleteSAMLProvider(ctx context.Context, actor audit.Actor, id uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var name string
		var linked int
		err := tx.QueryRow(ctx, `WITH d AS (DELETE FROM saml_providers WHERE id = $1 RETURNING name)
			SELECT d.name, (SELECT count(*) FROM saml_identities WHERE provider_id = $1) FROM d`, id).Scan(&name, &linked)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: actor, Action: "sso.saml_provider_delete", TargetType: "saml_provider",
			TargetID: id.String(), Outcome: audit.Success, Details: map[string]any{"name": name, "identities": linked}})
	})
}

// TestSAMLProvider checks a saved provider: its certificate, that its
// sign-on URL answers, and its metadata, when it has a metadata URL.
func (s *Service) TestSAMLProvider(ctx context.Context, id uuid.UUID) (*SAMLTestResult, error) {
	p, err := s.loadSAML(ctx, id)
	if err != nil {
		return nil, err
	}
	res := &SAMLTestResult{OK: true}
	add := func(name string, ok bool, detail string) {
		res.Checks = append(res.Checks, SAMLCheck{Name: name, OK: ok, Detail: detail})
		res.OK = res.OK && ok
	}
	_, certs, err := normalizeCertificates(p.Certificate)
	switch {
	case err != nil:
		add("Signing certificate", false, err.Error())
	default:
		now := time.Now()
		valid := false
		var latest time.Time
		for _, c := range certs {
			if now.After(c.NotBefore) && now.Before(c.NotAfter) {
				valid = true
			}
			if c.NotAfter.After(latest) {
				latest = c.NotAfter
			}
		}
		if valid {
			add("Signing certificate", true, "Valid until "+latest.UTC().Format("2006-01-02")+".")
		} else {
			add("Signing certificate", false, "Expired on "+latest.UTC().Format("2006-01-02")+". Paste the current one, or read the metadata again.")
		}
	}
	ctxT, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	if req, err := http.NewRequestWithContext(ctxT, http.MethodGet, p.SSOURL, nil); err == nil {
		if resp, err := s.client.Do(req); err != nil {
			add("Sign-on URL", false, "EasyRMM could not reach it: "+cut(err.Error(), 200))
		} else {
			_ = resp.Body.Close()
			add("Sign-on URL", resp.StatusCode < 500, fmt.Sprintf("Answered with HTTP %d.", resp.StatusCode))
		}
	}
	if p.MetadataURL != "" {
		md, err := s.FetchIDPMetadata(ctx, p.MetadataURL)
		switch {
		case err != nil:
			add("Metadata", false, err.Error())
		case md.EntityID != p.EntityID:
			add("Metadata", false, "The metadata now names a different entity ID ("+md.EntityID+"). Read it again and save.")
		case md.SSOURL != p.SSOURL || md.Certificate != p.Certificate:
			add("Metadata", false, "The identity provider's sign-on URL or certificate changed. Read the metadata again and save.")
		default:
			add("Metadata", true, "Matches what is saved.")
		}
	}
	return res, nil
}

// samlSP builds the library's service provider for one identity provider.
func (s *Service) samlSP(p *samlRow) (*saml.ServiceProvider, error) {
	return s.samlSPAt(p, s.Primary())
}

// samlSPAt is samlSP at one console name.
func (s *Service) samlSPAt(p *samlRow, origin string) (*saml.ServiceProvider, error) {
	_, certs, err := normalizeCertificates(p.Certificate)
	if err != nil {
		return nil, err
	}
	var keys []saml.KeyDescriptor
	for _, c := range certs {
		keys = append(keys, saml.KeyDescriptor{Use: "signing", KeyInfo: saml.KeyInfo{X509Data: saml.X509Data{
			X509Certificates: []saml.X509Certificate{{Data: base64.StdEncoding.EncodeToString(c.Raw)}}}}})
	}
	desc := saml.IDPSSODescriptor{SingleSignOnServices: []saml.Endpoint{{Binding: saml.HTTPRedirectBinding, Location: p.SSOURL}}}
	desc.KeyDescriptors = keys
	meta, err := url.Parse(s.SAMLEntityIDAt(origin))
	if err != nil {
		return nil, err
	}
	acs, err := url.Parse(s.SAMLACSURLAt(origin))
	if err != nil {
		return nil, err
	}
	slo, err := url.Parse(samlURLAt(origin, SAMLSLOPath))
	if err != nil {
		return nil, err
	}
	return &saml.ServiceProvider{
		EntityID: s.SAMLEntityIDAt(origin), MetadataURL: *meta, AcsURL: *acs, SloURL: *slo,
		IDPMetadata: &saml.EntityDescriptor{EntityID: p.EntityID, IDPSSODescriptors: []saml.IDPSSODescriptor{desc}},
		HTTPClient:  s.client,
	}, nil
}

// SAMLMetadata is the service provider's metadata, as XML, for identity
// providers that read it from a URL or a file.
func (s *Service) SAMLMetadata() ([]byte, error) { return s.SAMLMetadataAt(s.Primary()) }

// SAMLMetadataAt is the metadata at one console name.
func (s *Service) SAMLMetadataAt(origin string) ([]byte, error) {
	meta, _ := url.Parse(s.SAMLEntityIDAt(origin))
	acs, _ := url.Parse(s.SAMLACSURLAt(origin))
	slo, _ := url.Parse(samlURLAt(origin, SAMLSLOPath))
	sp := saml.ServiceProvider{EntityID: s.SAMLEntityIDAt(origin), MetadataURL: *meta, AcsURL: *acs, SloURL: *slo,
		MetadataOmitValidUntil: true}
	out, err := xml.MarshalIndent(sp.Metadata(), "", "  ")
	if err != nil {
		return nil, err
	}
	return append([]byte(xml.Header), out...), nil
}

// samlFlow is what the start step remembers in the browser, sealed.
type samlFlow struct {
	Provider uuid.UUID `json:"p"`
	// Origin is the console name the sign-in started at, whose entity ID and
	// assertion consumer URL the request named; empty in a flow begun before
	// names moved, which is the primary's.
	Origin    string `json:"o,omitempty"`
	RequestID string `json:"i"`
	State     string `json:"s"`
	ReturnTo  string `json:"r"`
	Expires   int64  `json:"e"`
}

// StartSAML begins a sign-in through a provider: the identity provider's
// URL with the signed-in request, and the sealed flow to keep in a cookie
// until the assertion comes back.
func (s *Service) StartSAML(ctx context.Context, providerID uuid.UUID, returnTo string) (redirect, sealed string, err error) {
	return s.StartSAMLAt(ctx, providerID, returnTo, s.Primary())
}

// StartSAMLAt is StartSAML at one console name: the request names that name's
// entity ID and assertion consumer URL, and the assertion must come back there.
func (s *Service) StartSAMLAt(ctx context.Context, providerID uuid.UUID, returnTo, origin string) (redirect, sealed string, err error) {
	p, err := s.loadSAML(ctx, providerID)
	if errors.Is(err, apperr.ErrNotFound) {
		return "", "", fail(FailUnavailable, err)
	}
	if err != nil {
		return "", "", err
	}
	if !p.Enabled {
		return "", "", fail(FailUnavailable, errors.New("provider is disabled"))
	}
	sp, err := s.samlSPAt(p, origin)
	if err != nil {
		return "", "", fail(FailUnavailable, err)
	}
	state := randomString()
	req, err := sp.MakeAuthenticationRequest(p.SSOURL, saml.HTTPRedirectBinding, saml.HTTPPostBinding)
	if err != nil {
		return "", "", fail(FailUnavailable, err)
	}
	u, err := req.Redirect(state, sp)
	if err != nil {
		return "", "", fail(FailUnavailable, err)
	}
	f := samlFlow{Provider: p.ID, Origin: origin, RequestID: req.ID, State: state, ReturnTo: SafeReturn(returnTo), Expires: s.now().Add(FlowTTL).Unix()}
	raw, err := json.Marshal(f)
	if err != nil {
		return "", "", err
	}
	if sealed, err = s.sealer.Seal(raw, samlFlowAD); err != nil {
		return "", "", err
	}
	return u.String(), sealed, nil
}

// samlIdentity is what a verified assertion says about the person.
type samlIdentity struct {
	Subject string
	Email   string
	Name    string
	Groups  []string
}

var (
	emailAttrs  = []string{"email", "mail", "emailaddress", "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/emailaddress", "urn:oid:0.9.2342.19200300.100.1.3"}
	nameAttrs   = []string{"displayname", "name", "cn", "http://schemas.microsoft.com/identity/claims/displayname", "http://schemas.xmlsoap.org/ws/2005/05/identity/claims/name", "urn:oid:2.16.840.1.113730.3.1.241"}
	groupsAttrs = []string{"groups", "memberof", "group", "http://schemas.microsoft.com/ws/2008/06/identity/claims/groups", "http://schemas.xmlsoap.org/claims/group"}
)

// attributes flattens an assertion's attributes: lower-cased name (and
// friendly name) to values.
func attributes(a *saml.Assertion) map[string][]string {
	out := map[string][]string{}
	for _, st := range a.AttributeStatements {
		for _, at := range st.Attributes {
			for _, k := range []string{at.Name, at.FriendlyName} {
				if k == "" {
					continue
				}
				k = strings.ToLower(k)
				for _, v := range at.Values {
					if v := strings.TrimSpace(v.Value); v != "" {
						out[k] = append(out[k], v)
					}
				}
			}
		}
	}
	return out
}

func pick(attrs map[string][]string, configured string, candidates []string) []string {
	if configured != "" {
		return attrs[strings.ToLower(configured)]
	}
	for _, c := range candidates {
		if v := attrs[c]; len(v) > 0 {
			return v
		}
	}
	return nil
}

// extractIdentity reads the person from a verified assertion.
func extractIdentity(a *saml.Assertion, m AttributeMapping) (samlIdentity, error) {
	var id samlIdentity
	if a.Subject == nil || a.Subject.NameID == nil || strings.TrimSpace(a.Subject.NameID.Value) == "" {
		return id, errors.New("the assertion has no NameID")
	}
	id.Subject = strings.TrimSpace(a.Subject.NameID.Value)
	if len(id.Subject) > 255 {
		return id, errors.New("the NameID is too long")
	}
	attrs := attributes(a)
	if v := pick(attrs, m.Email, emailAttrs); len(v) > 0 {
		id.Email = normalizeEmail(v[0])
	} else if m.Email == "" && strings.Contains(id.Subject, "@") {
		id.Email = normalizeEmail(id.Subject)
	}
	if v := pick(attrs, m.Name, nameAttrs); len(v) > 0 {
		id.Name = v[0]
	}
	id.Groups = pick(attrs, m.Groups, groupsAttrs)
	return id, nil
}

// grantsFor is the roles the group rules give these groups.
func grantsFor(rules []GroupRule, groups []string) []GroupRule {
	var out []GroupRule
	for _, r := range rules {
		for _, g := range groups {
			if strings.EqualFold(r.Group, g) && !slices.Contains(out, r) {
				out = append(out, r)
			}
		}
	}
	return out
}

// SAMLCallbackInput is the identity provider's POST to the assertion
// consumer service, and the flow cookie.
type SAMLCallbackInput struct {
	Sealed  string
	Request *http.Request // its form already parsed
}

// SAMLCallback completes a sign-in: it checks the flow, verifies the
// response (signature, audience, destination, times, InResponseTo), finds,
// links or creates the account, and signs in.
func (s *Service) SAMLCallback(ctx context.Context, in SAMLCallbackInput, meta auth.RequestMeta) (*Result, error) {
	f, err := s.openSAMLFlow(in.Sealed)
	if err != nil {
		return nil, fail(FailExpired, err)
	}
	if subtle.ConstantTimeCompare([]byte(in.Request.Form.Get("RelayState")), []byte(f.State)) != 1 {
		return nil, fail(FailExpired, errors.New("relay state does not match"))
	}
	p, err := s.loadSAML(ctx, f.Provider)
	if err != nil {
		return nil, fail(FailUnavailable, err)
	}
	details := map[string]any{"provider": p.Name, "providerId": p.ID.String()}
	refuse := func(code, label string, extra map[string]any, err error) (*Result, error) {
		d := map[string]any{"method": "saml", "reason": code}
		for k, v := range details {
			d[k] = v
		}
		for k, v := range extra {
			d[k] = v
		}
		_ = s.audit.Record(ctx, audit.Event{Actor: audit.Actor{Type: audit.ActorUser, Label: label, SourceIP: meta.IP, UserAgent: meta.UserAgent},
			Action: "auth.login", Outcome: audit.Failure, Details: d})
		return nil, fail(code, err)
	}
	if !p.Enabled {
		return refuse(FailUnavailable, "", nil, errors.New("provider is disabled"))
	}
	if in.Request.Form.Get("SAMLart") != "" {
		return refuse(FailProvider, "", map[string]any{"error": "artifact binding is not supported"}, errors.New("artifact binding"))
	}
	origin := f.Origin
	if origin == "" {
		origin = s.Primary()
	}
	sp, err := s.samlSPAt(p, origin)
	if err != nil {
		return refuse(FailUnavailable, "", map[string]any{"error": cut(err.Error(), 300)}, err)
	}
	assertion, err := sp.ParseResponse(in.Request, []string{f.RequestID})
	if err != nil {
		// The library's public error is deliberately vague; the private
		// reason is for the audit log.
		reason := err.Error()
		var ire *saml.InvalidResponseError
		if errors.As(err, &ire) && ire.PrivateErr != nil {
			reason = ire.PrivateErr.Error()
		}
		return refuse(FailProvider, "", map[string]any{"error": "assertion: " + cut(reason, 300)}, err)
	}
	id, err := extractIdentity(assertion, p.AttributeMapping)
	if err != nil {
		return refuse(FailProvider, "", map[string]any{"error": cut(err.Error(), 300)}, err)
	}
	details["subject"] = id.Subject
	details["email"] = id.Email

	userID, linked, created, code, err := s.samlResolve(ctx, p, id, meta)
	if err != nil {
		return nil, err
	}
	if code != "" {
		return refuse(code, id.Email, nil, errors.New(code))
	}
	if linked {
		details["linked"] = true
	}
	if created {
		details["created"] = true
	}
	token, sess, err := s.auth.SignInExternal(ctx, auth.ExternalSignIn{
		UserID: userID, Email: id.Email, Method: "saml", Details: details, SecondFactorDone: p.TrustMFA,
	}, meta)
	switch {
	case errors.Is(err, auth.ErrRateLimited):
		return nil, fail(FailRateLimited, err)
	case errors.Is(err, auth.ErrAccountUnavailable):
		return nil, fail(FailAccountState, err)
	case err != nil:
		return nil, err
	}
	// A sign-in that completed at this name proves the provider accepts its
	// assertion consumer URL (ADR-0061). Best effort: the sign-in has succeeded.
	_ = s.confirmSAML(ctx, p.ID, origin, "sign_in")
	return &Result{Token: token, Session: sess, ReturnTo: f.ReturnTo}, nil
}

func (s *Service) openSAMLFlow(sealed string) (*samlFlow, error) {
	if sealed == "" {
		return nil, errors.New("no sign-in in progress in this browser")
	}
	raw, err := s.sealer.Open(sealed, samlFlowAD)
	if err != nil {
		return nil, err
	}
	var f samlFlow
	if err := json.Unmarshal(raw, &f); err != nil {
		return nil, err
	}
	if s.now().Unix() > f.Expires {
		return nil, errors.New("the sign-in took too long")
	}
	return &f, nil
}

// samlResolve finds the EasyRMM user for an assertion: the linked identity,
// else the active account with the same email (linked now), else, with
// automatic provisioning and a group rule that matches, a new account. A
// non-empty code is a refusal.
func (s *Service) samlResolve(ctx context.Context, p *samlRow, id samlIdentity, meta auth.RequestMeta) (userID uuid.UUID, linked, created bool, code string, err error) {
	actor := func(uid uuid.UUID) audit.Actor {
		return audit.Actor{Type: audit.ActorUser, ID: uid, Label: id.Email, SourceIP: meta.IP, UserAgent: meta.UserAgent}
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `UPDATE saml_identities SET last_used_at = now() WHERE provider_id = $1 AND subject = $2 RETURNING user_id`,
			p.ID, id.Subject).Scan(&userID)
		if err == nil {
			return nil
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		at := strings.LastIndexByte(id.Email, '@')
		switch {
		case id.Email == "" || at < 1:
			code = FailNoAccount
			return nil
		case !containsDomain(p.AllowedDomains, id.Email[at+1:]):
			code = FailDomain
			return nil
		}
		var other bool
		err = tx.QueryRow(ctx, `SELECT u.id, EXISTS (SELECT 1 FROM saml_identities i WHERE i.provider_id = $2 AND i.user_id = u.id)
			FROM users u WHERE u.email = $1 AND u.status = 'active' FOR UPDATE`, id.Email, p.ID).Scan(&userID, &other)
		switch {
		case errors.Is(err, pgx.ErrNoRows):
			grants := grantsFor(p.GroupMapping, id.Groups)
			if !p.JITProvisioning || len(grants) == 0 {
				code = FailNoAccount
				return nil
			}
			name := strings.TrimSpace(id.Name)
			if name == "" {
				name = id.Email[:at]
			}
			if utf8.RuneCountInString(name) > 200 {
				name = string([]rune(name)[:200])
			}
			if err := tx.QueryRow(ctx, `INSERT INTO users (email, display_name, status) VALUES ($1, $2, 'active') RETURNING id`,
				id.Email, name).Scan(&userID); err != nil {
				return err
			}
			for _, g := range grants {
				if _, err := tx.Exec(ctx, `INSERT INTO role_assignments (user_id, role, organization_id) VALUES ($1, $2, $3)
					ON CONFLICT DO NOTHING`, userID, g.Role, g.OrganizationID); err != nil {
					return err
				}
			}
			created = true
			if err := s.audit.Write(ctx, tx, audit.Event{Actor: actor(userID), Action: "user.sso_provision", TargetType: "user",
				TargetID: userID.String(), Outcome: audit.Success,
				Details: map[string]any{"provider": p.Name, "providerId": p.ID.String(), "email": id.Email, "roles": len(grants)}}); err != nil {
				return err
			}
		case err != nil:
			return err
		case other:
			code = FailLinkedOther
			return nil
		}
		if _, err := tx.Exec(ctx, `INSERT INTO saml_identities (provider_id, subject, user_id, email, last_used_at)
			VALUES ($1, $2, $3, $4, now())`, p.ID, id.Subject, userID, id.Email); err != nil {
			return err
		}
		linked = true
		return s.audit.Write(ctx, tx, audit.Event{Actor: actor(userID), Action: "auth.sso_link", TargetType: "user",
			TargetID: userID.String(), Outcome: audit.Success,
			Details: map[string]any{"provider": p.Name, "providerId": p.ID.String(), "subject": id.Subject, "email": id.Email, "protocol": "saml"}})
	})
	if database.IsUniqueViolation(err) {
		return uuid.Nil, false, false, FailLinkedOther, nil
	}
	return userID, linked, created, code, err
}
