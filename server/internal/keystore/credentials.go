package keystore

import (
	"context"
	"errors"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Stored credentials (ADR-0066, slice 7). The record is documentation; the
// secret is sealed to the organization's credential key, a key pair of its
// own beside the one that opens recovery keys, and revealed only by the
// keystore, with step-up, a stated reason, the limits and an audit record
// written in the transaction that asks for it. The secret is never in a
// list, another answer, a search term, an export, a log, an error or an
// audit record's details.

// Audit actions of credentials. None carries a secret, a user name or a name.
const (
	ActionCredentialCreate = "credential.create" //nolint:gosec // an audit action, not a credential
	ActionCredentialUpdate = "credential.update" //nolint:gosec // an audit action, not a credential
	ActionCredentialDelete = "credential.delete" //nolint:gosec // an audit action, not a credential
	ActionCredentialReveal = "credential.reveal" //nolint:gosec // an audit action, not a credential
	ActionCredentialCopy   = "credential.copy"   //nolint:gosec // an audit action, not a credential
	// AlertCredentialLimit is raised when the server's limit on reads was reached.
	AlertCredentialLimit = "credential_read_limit" //nolint:gosec // an alert kind, not a credential
)

// Limits and sizes.
const (
	MaxSecretBytes = 1000
	// MaxKeySecretBytes is what a private key or a backup file's password may
	// hold (kinds ssh_key, ssh_host_key and ca_backup): an RSA-4096 key in
	// OpenSSH format is about 3.4 KB.
	MaxKeySecretBytes     = 8192
	MaxCredentialName     = 200
	MaxCredentialUsername = 200
	MaxCredentialNotes    = 2000
	MaxCredentialLinks    = 50
	MaxCredentialsAtLevel = 2000
	CredReasonMax         = 200
	CredUserReads         = 20
	CredUserWindow        = 10 * time.Minute
	CredOrgReads          = 200
	CredOrgWindow         = time.Hour
	deniedPerCaller       = 20
	deniedWindow          = 10 * time.Minute
)

// CredentialKinds are the kinds of credential.
var CredentialKinds = []string{"login", "licence_key", "wifi_key", "bmc", "other", KindSSHKey, KindSSHHostKey, KindCABackup, KindADAccount}

// The kinds that the system makes (WP-K, owner plan 2026-12-05). A person
// does not type these into the documentation; the SSH key library, the SSH
// tab and the CA backups store them, sealed on the way in.
const (
	// KindSSHKey is a private key of the organization's SSH key library, or
	// one placed on a computer.
	KindSSHKey = "ssh_key"
	// KindSSHHostKey is a computer's SSH host key, backed up before a change.
	KindSSHHostKey = "ssh_host_key"
	// KindCABackup is the password of a CA backup file that holds its key.
	KindCABackup = "ca_backup"
)

// systemKinds are the kinds only the system's own stores add.
var systemKinds = []string{KindSSHKey, KindSSHHostKey, KindCABackup}

// IsSystemKind says whether a kind is one the console's documentation
// panel does not make or change.
func IsSystemKind(kind string) bool { return slices.Contains(systemKinds, kind) }

// MaxSecretFor is the most bytes a secret of the kind holds.
func MaxSecretFor(kind string) int {
	if IsSystemKind(kind) {
		return MaxKeySecretBytes
	}
	return MaxSecretBytes
}

// revealPermission is what a person needs to read a secret of the kind: the
// right to harden a computer for SSH keys, to manage the CA for its backup
// passwords, and to read credentials for everything else.
func revealPermission(kind string) rbac.Permission {
	switch kind {
	case KindSSHKey, KindSSHHostKey:
		return rbac.PermDeviceHarden
	case KindCABackup:
		return rbac.PermCAManage
	}
	return rbac.PermDocCredentialReveal
}

// KindBMC is the kind of a management controller's account (ADR-0098). Besides
// the reveal every credential has, it is opened for the site's BMC reader job
// (ReadForReader) and for nothing else.
const KindBMC = "bmc"

// Credential is a credential's record. The secret is never in it; the user
// name is empty for a caller without doc.credential_reveal.
type Credential struct {
	ID             uuid.UUID        `json:"id"`
	OrganizationID uuid.UUID        `json:"organizationId"`
	SiteID         *uuid.UUID       `json:"siteId"`
	Name           string           `json:"name"`
	Kind           string           `json:"kind"`
	Username       string           `json:"username"`
	URL            string           `json:"url"`
	Notes          string           `json:"notes"`
	HasSecret      bool             `json:"hasSecret"`
	SecretSetAt    *time.Time       `json:"secretSetAt"`
	Links          []CredentialLink `json:"links"`
	CreatedBy      string           `json:"createdBy"`
	UpdatedBy      string           `json:"updatedBy"`
	CreatedAt      time.Time        `json:"createdAt"`
	UpdatedAt      time.Time        `json:"updatedAt"`
	CanManage      bool             `json:"canManage"`
	CanReveal      bool             `json:"canReveal"`
}

// CredentialLink says where a credential is used: an asset or a page.
type CredentialLink struct {
	Kind string    `json:"kind"`
	ID   uuid.UUID `json:"id"`
	Name string    `json:"name"`
}

// CredentialInput is a new credential. The secret is write-only.
type CredentialInput struct {
	Name     string           `json:"name"`
	Kind     string           `json:"kind"`
	Username string           `json:"username"`
	URL      string           `json:"url"`
	Notes    string           `json:"notes"`
	Secret   string           `json:"secret"`
	Links    []CredentialLink `json:"links"`
}

// CredentialPatch changes what it names. A secret replaces the stored one.
type CredentialPatch struct {
	Name     *string           `json:"name"`
	Kind     *string           `json:"kind"`
	Username *string           `json:"username"`
	URL      *string           `json:"url"`
	Notes    *string           `json:"notes"`
	Secret   *string           `json:"secret"`
	Links    *[]CredentialLink `json:"links"`
}

// RevealInput is a request to read a secret. Purpose is "reveal" (shown for
// 30 seconds) or "copy" (written to the clipboard, never rendered).
type RevealInput struct {
	Purpose string `json:"purpose"`
	Reason  string `json:"reason"`
}

// credentialDenials bounds the audit records of refusals: at most one per
// caller, action, target and organization in ten minutes, and 20 a caller in
// ten minutes (ADR-0063's bound).
type credentialDenials struct {
	mu   sync.Mutex
	seen map[string]time.Time
	by   map[uuid.UUID][]time.Time
}

func (d *credentialDenials) allow(now time.Time, caller uuid.UUID, key string) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.seen == nil {
		d.seen, d.by = map[string]time.Time{}, map[uuid.UUID][]time.Time{}
	}
	if t, ok := d.seen[key]; ok && now.Sub(t) < deniedWindow {
		return false
	}
	recent := d.by[caller][:0]
	for _, t := range d.by[caller] {
		if now.Sub(t) < deniedWindow {
			recent = append(recent, t)
		}
	}
	if len(recent) >= deniedPerCaller {
		d.by[caller] = recent
		return false
	}
	d.by[caller] = append(recent, now)
	d.seen[key] = now
	if len(d.seen) > 5000 {
		for k, t := range d.seen {
			if now.Sub(t) >= deniedWindow {
				delete(d.seen, k)
			}
		}
	}
	return true
}

func credLevel(org uuid.UUID, site *uuid.UUID) rbac.Resource {
	if site == nil {
		return rbac.Org(org)
	}
	return rbac.Site(org, *site)
}

// CredentialSubject reads "organization:{id}" or "site:{id}".
func CredentialSubject(s string) (kind string, id uuid.UUID, err error) {
	k, v, ok := strings.Cut(s, ":")
	if !ok || (k != "organization" && k != "site") {
		return "", uuid.Nil, apperr.Invalid("subject", "Use organization:ID or site:ID.")
	}
	id, err = uuid.Parse(v)
	if err != nil {
		return "", uuid.Nil, apperr.Invalid("subject", "The ID is not valid.")
	}
	return k, id, nil
}

func (s *Service) credLevelOf(ctx context.Context, c access.Caller, kind string, id uuid.UUID) (org uuid.UUID, site *uuid.UUID, err error) {
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if kind == "organization" {
			return tx.QueryRow(ctx, `SELECT id FROM organizations WHERE id = $1`, id).Scan(&org)
		}
		site = &id
		return tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, id).Scan(&org)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, nil, apperr.NotFound()
	}
	return org, site, err
}

const recordColumns = `c.id, c.organization_id, c.site_id, c.name, c.kind, c.username, c.url, c.notes,
	EXISTS (SELECT 1 FROM credential_secrets s WHERE s.credential_id = c.id), c.secret_set_at, c.created_by, c.updated_by, c.created_at, c.updated_at`

func scanCredential(row pgx.Row) (Credential, error) {
	var x Credential
	err := row.Scan(&x.ID, &x.OrganizationID, &x.SiteID, &x.Name, &x.Kind, &x.Username, &x.URL, &x.Notes,
		&x.HasSecret, &x.SecretSetAt, &x.CreatedBy, &x.UpdatedBy, &x.CreatedAt, &x.UpdatedAt)
	x.Links = []CredentialLink{}
	return x, err
}

// shape applies the caller's rights to a record: the user name only with
// doc.credential_reveal, the flags for the console.
func shape(c access.Caller, x *Credential) {
	where := credLevel(x.OrganizationID, x.SiteID)
	x.CanManage = c.Can(rbac.PermDocManage, where)
	x.CanReveal = c.Can(revealPermission(x.Kind), where)
	if !x.CanReveal {
		x.Username = ""
	}
}

// loadLinks fills in the links of the credentials, with the names of what
// they link to, as far as the caller's scope shows.
func loadLinks(ctx context.Context, tx pgx.Tx, xs []Credential) error {
	if len(xs) == 0 {
		return nil
	}
	ids := make([]uuid.UUID, len(xs))
	idx := map[uuid.UUID]int{}
	for i, x := range xs {
		ids[i] = x.ID
		idx[x.ID] = i
	}
	rows, err := tx.Query(ctx, `SELECT l.credential_id, CASE WHEN l.asset_id IS NOT NULL THEN 'asset' ELSE 'page' END,
			coalesce(l.asset_id, l.page_id), coalesce(a.name, p.title, '')
		FROM credential_links l LEFT JOIN assets a ON a.id = l.asset_id LEFT JOIN doc_pages p ON p.id = l.page_id
		WHERE l.credential_id = ANY ($1) ORDER BY 2, 4`, ids)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var cid uuid.UUID
		var l CredentialLink
		if err := rows.Scan(&cid, &l.Kind, &l.ID, &l.Name); err != nil {
			return err
		}
		xs[idx[cid]].Links = append(xs[idx[cid]].Links, l)
	}
	return rows.Err()
}

// ListCredentials lists the credentials of an organization or a site: names,
// kinds, addresses and links for anyone with doc.view; the user name too for
// those with doc.credential_reveal. Never a secret.
func (s *Service) ListCredentials(ctx context.Context, c access.Caller, kind string, id uuid.UUID) ([]Credential, error) {
	return s.ListCredentialsWith(ctx, c, kind, id, false)
}

// ListCredentialsWith is ListCredentials; computers' SSH host keys, one set
// for each computer, are left out unless asked for.
func (s *Service) ListCredentialsWith(ctx context.Context, c access.Caller, kind string, id uuid.UUID, hostKeys bool) ([]Credential, error) {
	org, site, err := s.credLevelOf(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, credLevel(org, site)); err != nil {
		return nil, err
	}
	cond := `c.organization_id = $1 AND c.site_id IS NULL`
	if site != nil {
		cond = `c.site_id = $1`
	}
	if !hostKeys {
		cond += ` AND c.kind <> 'ssh_host_key'`
	}
	out := []Credential{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+recordColumns+` FROM credentials c WHERE `+cond+` ORDER BY lower(c.name), c.id LIMIT $2`, id, MaxCredentialsAtLevel)
		if err != nil {
			return err
		}
		for rows.Next() {
			x, err := scanCredential(rows)
			if err != nil {
				rows.Close()
				return err
			}
			out = append(out, x)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		return loadLinks(ctx, tx, out)
	})
	if err != nil {
		return nil, err
	}
	for i := range out {
		shape(c, &out[i])
	}
	return out, nil
}

// GetCredential reads one credential's record.
func (s *Service) GetCredential(ctx context.Context, c access.Caller, id uuid.UUID) (*Credential, error) {
	var x Credential
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		x, err = scanCredential(tx.QueryRow(ctx, `SELECT `+recordColumns+` FROM credentials c WHERE c.id = $1`, id))
		if err != nil {
			return err
		}
		xs := []Credential{x}
		if err := loadLinks(ctx, tx, xs); err != nil {
			return err
		}
		x = xs[0]
		return nil
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, credLevel(x.OrganizationID, x.SiteID)); err != nil {
		return nil, err
	}
	shape(c, &x)
	return &x, nil
}

func checkCredential(name, kind, username, url, notes *string) error {
	f := apperr.Fields{}
	if name != nil {
		*name = docs.CleanLine(*name)
		f.Check(*name != "", "name", "Enter a name.")
		f.Check(utf8.RuneCountInString(*name) <= MaxCredentialName, "name", "Use at most 200 characters.")
	}
	if kind != nil {
		f.Check(slices.Contains(CredentialKinds, *kind), "kind", "Choose a login, a licence key, a Wi-Fi key, a controller account or other.")
	}
	if username != nil {
		*username = docs.CleanLine(*username)
		f.Check(utf8.RuneCountInString(*username) <= MaxCredentialUsername, "username", "Use at most 200 characters.")
	}
	if url != nil {
		*url = docs.CleanLine(*url)
		if *url != "" {
			u, ok := docs.NormalizeWebsite(*url)
			f.Check(ok, "url", "Enter a web address that starts with http:// or https://.")
			*url = u
		}
	}
	if notes != nil {
		*notes = docs.CleanText(*notes)
		f.Check(utf8.RuneCountInString(*notes) <= MaxCredentialNotes, "notes", "Use at most 2,000 characters.")
	}
	return f.Err()
}

func checkSecret(kind, secret string) error {
	switch {
	case secret == "":
		return apperr.Invalid("secret", "Enter the secret.")
	case len(secret) > MaxSecretFor(kind):
		return apperr.Invalid("secret", "A secret holds at most 1,000 bytes.")
	case !utf8.ValidString(secret) || strings.ContainsRune(secret, 0):
		return apperr.Invalid("secret", "The secret holds a character that cannot be stored.")
	}
	return nil
}

// CredentialKey is an organization's active credential key: its ID and the
// public half that secrets are sealed to. The private half stays wrapped, in
// the keystore's care.
type CredentialKey struct {
	ID      uuid.UUID
	Public  []byte
	wrapped string
}

// errNoOrgKey is the answer when an organization has no credential key yet
// and the keystore cannot make one now: it must be open once for that.
var errNoOrgKey = apperr.Unavailable("keystore_needs_open", "The keystore must be open once to make this organization's key.")

// loadCredentialKey reads the organization's active credential key, nil when
// it has none. It asks the database only: a sealed keystore does not matter,
// since sealing a secret needs the public half alone.
func (s *Service) loadCredentialKey(ctx context.Context, org uuid.UUID) (*CredentialKey, error) {
	var k CredentialKey
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, public_key, wrapped_private FROM keystore_org_keys
			WHERE organization_id = $1 AND purpose = 'credential' AND state = 'active'`, org).Scan(&k.ID, &k.Public, &k.wrapped)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &k, nil
}

// OrgCredentialKey returns the organization's active credential key. An
// existing key loads whatever the keystore's state, so a sealed keystore
// still lets secrets be sealed to it (ADR-0081). Making the first key needs
// the keystore ready (unsealed, recovery verified). It is the person's own
// act or a job's result, so the dev-scope guard does not apply here; the
// system's automatic callers use SealForSystem.
func (s *Service) OrgCredentialKey(ctx context.Context, org uuid.UUID) (*CredentialKey, error) {
	if s.ks == nil {
		return nil, apperr.Unavailable("keystore_unavailable", "The keystore cannot be reached.")
	}
	key, err := s.loadCredentialKey(ctx, org)
	if err != nil || key != nil {
		return key, err
	}
	if err := s.ready(ctx); err != nil {
		if errors.Is(err, ErrUnavailable) {
			return nil, unavailableErr(err)
		}
		return nil, errNoOrgKey
	}
	id := uuid.New()
	made, err := s.ks.CreateOrgKey(ctx, org.String(), id.String(), "credential")
	if err != nil {
		_, out := mapReadError(err)
		return nil, out
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var cur CredentialKey
		err := tx.QueryRow(ctx, `SELECT id, public_key, wrapped_private FROM keystore_org_keys
			WHERE organization_id = $1 AND purpose = 'credential' AND state = 'active'`, org).Scan(&cur.ID, &cur.Public, &cur.wrapped)
		if err == nil {
			key = &cur // a concurrent request made one first; the wrapped copy is dropped
			return nil
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO keystore_org_keys (id, organization_id, purpose, version, public_key, wrapped_private, kek_version)
			VALUES ($1, $2, 'credential', 1, $3, $4, $5)`, id, org, made.PublicKey, made.WrappedPrivate, made.KEKVersion); err != nil {
			return err
		}
		key = &CredentialKey{ID: id, Public: made.PublicKey, wrapped: made.WrappedPrivate}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: audit.SystemActor("keystore"), Action: ActionOrgKeyCreated, Outcome: audit.Success,
			OrganizationID: org, TargetType: "organization", TargetID: org.String(),
			Details: map[string]any{"keyId": id.String(), "kekVersion": made.KEKVersion, "purpose": "credential"},
		})
	})
	return key, err
}

// credentialContext names what a secret is sealed for: the organization, the
// credential and the key, so a record copied to another credential or
// organization does not open.
func credentialContext(org, cred, keyID uuid.UUID) EscrowContext {
	return EscrowContext{Org: org.String(), Device: "credential", Volume: cred.String(), Protector: "secret", OrgKey: keyID.String()}
}

func (c EscrowContext) crypto() escrowcrypto.Context {
	return escrowcrypto.Context{Org: c.Org, Device: c.Device, Volume: c.Volume, Protector: c.Protector, OrgKey: c.OrgKey}
}

// sealSecret seals a secret to the organization's credential key. The
// plaintext is in this process only from the request to here.
func sealSecret(key *CredentialKey, org, cred uuid.UUID, secret string) (enc, ct []byte, err error) {
	b := []byte(secret)
	defer clear(b)
	return escrowcrypto.SealRaw(key.Public, credentialContext(org, cred, key.ID).crypto().Info(), b)
}

func credentialEvent(c access.Caller, action string, x *Credential, d map[string]any) audit.Event {
	e := audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: x.OrganizationID,
		TargetType: "credential", TargetID: x.ID.String(), Details: d}
	if x.SiteID != nil {
		e.SiteID = *x.SiteID
	}
	return e
}

// writeCredentialTerms makes a credential findable by its name, and only its
// name.
func writeCredentialTerms(ctx context.Context, tx pgx.Tx, x *Credential, name string) error {
	if _, err := tx.Exec(ctx, `DELETE FROM doc_search_terms WHERE credential_id = $1`, x.ID); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `INSERT INTO doc_search_terms (organization_id, site_id, term, credential_id)
		SELECT $1, $2, t, $3 FROM (SELECT DISTINCT unnest(tsvector_to_array(to_tsvector('simple', $4))) AS t) x
		WHERE octet_length(t) <= 64 LIMIT 100`, x.OrganizationID, x.SiteID, x.ID, name)
	return err
}

// writeLinks replaces a credential's links with those given, checked to be
// assets and pages of its organization.
func writeLinks(ctx context.Context, tx pgx.Tx, x *Credential, links []CredentialLink) error {
	if len(links) > MaxCredentialLinks {
		return apperr.Invalid("links", "A credential links to at most 50 assets and pages.")
	}
	if _, err := tx.Exec(ctx, `DELETE FROM credential_links WHERE credential_id = $1`, x.ID); err != nil {
		return err
	}
	seen := map[uuid.UUID]bool{}
	for _, l := range links {
		if seen[l.ID] {
			continue
		}
		seen[l.ID] = true
		var q string
		switch l.Kind {
		case "asset":
			q = `INSERT INTO credential_links (credential_id, organization_id, asset_id)
				SELECT $1, $2, a.id FROM assets a WHERE a.id = $3 AND a.organization_id = $2`
		case "page":
			q = `INSERT INTO credential_links (credential_id, organization_id, page_id)
				SELECT $1, $2, p.id FROM doc_pages p WHERE p.id = $3 AND p.organization_id = $2 AND p.deleted_at IS NULL`
		default:
			return apperr.Invalid("links", "Link to an asset or a page.")
		}
		tag, err := tx.Exec(ctx, q, x.ID, x.OrganizationID, l.ID)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return apperr.Invalid("links", "Link only to assets and pages of this organization.")
		}
	}
	return nil
}

// CreateCredential adds a credential at an organization or a site, with its
// secret sealed to the organization's credential key.
func (s *Service) CreateCredential(ctx context.Context, c access.Caller, kind string, id uuid.UUID, in CredentialInput) (*Credential, error) {
	org, site, err := s.credLevelOf(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	where := credLevel(org, site)
	if err := c.Require(rbac.PermDocView, where); err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, where); err != nil {
		return nil, err
	}
	if in.Kind == "" {
		in.Kind = "login"
	}
	if err := checkCredential(&in.Name, &in.Kind, &in.Username, &in.URL, &in.Notes); err != nil {
		return nil, err
	}
	if IsSystemKind(in.Kind) {
		return nil, apperr.Invalid("kind", "Keys are added in the SSH key library and the CA backups, not here.")
	}
	if in.Kind == KindADAccount {
		return nil, errADCard
	}
	if err := checkSecret(in.Kind, in.Secret); err != nil {
		return nil, err
	}
	key, err := s.OrgCredentialKey(ctx, org)
	if err != nil {
		return nil, err
	}
	cid := uuid.New()
	enc, ct, err := sealSecret(key, org, cid, in.Secret)
	if err != nil {
		return nil, err
	}
	x := &Credential{ID: cid, OrganizationID: org, SiteID: site}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO credentials (id, organization_id, site_id, name, kind, username, url, notes, created_by, updated_by, secret_set_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $9, now())`, cid, org, site, in.Name, in.Kind, in.Username, in.URL, in.Notes, c.Actor.Label); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO credential_secrets (credential_id, organization_id, key_id, enc, ciphertext) VALUES ($1, $2, $3, $4, $5)`,
			cid, org, key.ID, enc, ct); err != nil {
			return err
		}
		if err := writeLinks(ctx, tx, x, in.Links); err != nil {
			return err
		}
		if err := writeCredentialTerms(ctx, tx, x, in.Name); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, credentialEvent(c, ActionCredentialCreate, x, map[string]any{"kind": in.Kind, "links": len(in.Links)}))
	})
	if err != nil {
		return nil, err
	}
	return s.GetCredential(ctx, c, cid)
}

// UpdateCredential changes a credential's record and, when a secret is
// given, replaces the stored one. Writing a secret needs no reveal.
func (s *Service) UpdateCredential(ctx context.Context, c access.Caller, id uuid.UUID, p CredentialPatch) (*Credential, error) {
	cur, err := s.GetCredential(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, credLevel(cur.OrganizationID, cur.SiteID)); err != nil {
		return nil, err
	}
	if err := checkCredential(p.Name, p.Kind, p.Username, p.URL, p.Notes); err != nil {
		return nil, err
	}
	if cur.Kind == KindADAccount || (p.Kind != nil && *p.Kind == KindADAccount) {
		return nil, errADCard
	}
	var enc, ct []byte
	var key *CredentialKey
	if p.Kind != nil && *p.Kind != cur.Kind && (IsSystemKind(*p.Kind) || IsSystemKind(cur.Kind)) {
		return nil, apperr.Invalid("kind", "The kind of a key cannot be changed.")
	}
	if p.Secret != nil {
		kind := cur.Kind
		if p.Kind != nil {
			kind = *p.Kind
		}
		if err := checkSecret(kind, *p.Secret); err != nil {
			return nil, err
		}
		if key, err = s.OrgCredentialKey(ctx, cur.OrganizationID); err != nil {
			return nil, err
		}
		if enc, ct, err = sealSecret(key, cur.OrganizationID, id, *p.Secret); err != nil {
			return nil, err
		}
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var name, kind, username, url, notes string
		if err := tx.QueryRow(ctx, `SELECT name, kind, username, url, notes FROM credentials WHERE id = $1 FOR UPDATE`, id).Scan(&name, &kind, &username, &url, &notes); err != nil {
			return err
		}
		pick := func(v *string, old string) string {
			if v != nil {
				return *v
			}
			return old
		}
		name, kind, username, url, notes = pick(p.Name, name), pick(p.Kind, kind), pick(p.Username, username), pick(p.URL, url), pick(p.Notes, notes)
		if _, err := tx.Exec(ctx, `UPDATE credentials SET name = $2, kind = $3, username = $4, url = $5, notes = $6, updated_by = $7 WHERE id = $1`,
			id, name, kind, username, url, notes, c.Actor.Label); err != nil {
			return err
		}
		if p.Secret != nil {
			if _, err := tx.Exec(ctx, `INSERT INTO credential_secrets (credential_id, organization_id, key_id, enc, ciphertext) VALUES ($1, $2, $3, $4, $5)
				ON CONFLICT (credential_id) DO UPDATE SET key_id = EXCLUDED.key_id, enc = EXCLUDED.enc, ciphertext = EXCLUDED.ciphertext, set_at = now()`,
				id, cur.OrganizationID, key.ID, enc, ct); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `UPDATE credentials SET secret_set_at = now() WHERE id = $1`, id); err != nil {
				return err
			}
		}
		if p.Links != nil {
			if err := writeLinks(ctx, tx, cur, *p.Links); err != nil {
				return err
			}
		}
		if p.Name != nil {
			if err := writeCredentialTerms(ctx, tx, cur, name); err != nil {
				return err
			}
		}
		return s.audit.Write(ctx, tx, credentialEvent(c, ActionCredentialUpdate, cur, map[string]any{"secretReplaced": p.Secret != nil, "linksChanged": p.Links != nil}))
	})
	if err != nil {
		return nil, err
	}
	return s.GetCredential(ctx, c, id)
}

// DeleteCredential removes a credential and its sealed secret.
func (s *Service) DeleteCredential(ctx context.Context, c access.Caller, id uuid.UUID) error {
	cur, err := s.GetCredential(ctx, c, id)
	if err != nil {
		return err
	}
	if err := c.Require(rbac.PermDocManage, credLevel(cur.OrganizationID, cur.SiteID)); err != nil {
		return err
	}
	if cur.Kind == KindADAccount {
		return errADCard
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var used int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM bmcs WHERE credential_id = $1`, id).Scan(&used); err != nil {
			return err
		}
		if used > 0 {
			return apperr.Conflict("credential_in_use", "A controller in a site's BMC list uses this account. Remove the controller or give it another account first.")
		}
		if _, err := tx.Exec(ctx, `DELETE FROM credentials WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, credentialEvent(c, ActionCredentialDelete, cur, nil))
	})
}

// RevealResult holds a secret. Wipe it when done.
type RevealResult struct{ Secret []byte }

// Wipe zeroes the secret.
func (r *RevealResult) Wipe() {
	if r != nil {
		clear(r.Secret)
	}
}

func (s *Service) refuseCredential(ctx context.Context, c access.Caller, x *Credential, in RevealInput, code string, err error) error {
	action := ActionCredentialReveal
	if in.Purpose == "copy" {
		action = ActionCredentialCopy
	}
	if s.denials.allow(s.now(), c.Actor.ID, c.Actor.ID.String()+"|"+action+"|"+x.ID.String()+"|"+x.OrganizationID.String()) {
		e := credentialEvent(c, action, x, map[string]any{"code": code})
		e.Outcome = audit.Denied
		werr := s.audit.Record(context.WithoutCancel(ctx), e)
		s.warn("auditing a refused credential read", werr)
	}
	return err
}

// RevealCredential releases one secret to a person who holds
// doc.credential_reveal at its organization or site, after step-up, with a
// stated reason, within the limits. The audit record, the count for the
// limits and the keystore's read are one transaction, committed before the
// secret is returned; if the record cannot be written, nothing is answered.
func (s *Service) RevealCredential(ctx context.Context, c access.Caller, id uuid.UUID, in RevealInput) (*RevealResult, error) {
	if c.IsSystem() || c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	x, err := s.GetCredential(ctx, c, id)
	if err != nil {
		return nil, err // not visible: not found, and no record
	}
	if in.Purpose != "reveal" && in.Purpose != "copy" {
		return nil, apperr.Invalid("purpose", "Use reveal or copy.")
	}
	in.Reason = docs.CleanLine(in.Reason)
	where := credLevel(x.OrganizationID, x.SiteID)
	if !c.Can(revealPermission(x.Kind), where) {
		return nil, s.refuseCredential(ctx, c, x, in, "no_permission", apperr.Forbidden())
	}
	if s.stepUp == nil {
		return nil, s.refuseCredential(ctx, c, x, in, "no_step_up", apperr.Forbidden())
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return nil, s.refuseCredential(ctx, c, x, in, "step_up_required", err)
	}
	if in.Reason == "" || utf8.RuneCountInString(in.Reason) > CredReasonMax {
		return nil, apperr.Invalid("reason", "Say why you need it, in at most 200 characters.")
	}
	if !x.HasSecret {
		return nil, apperr.Conflict("no_secret", "This credential has no secret stored.")
	}
	if s.ks == nil {
		return nil, apperr.Unavailable("keystore_unavailable", "The keystore cannot be reached.")
	}
	if err := s.ready(ctx); err != nil {
		return nil, s.refuseCredential(ctx, c, x, in, "keystore_not_ready", unavailableErr(err))
	}
	user := c.Principal.UserID
	if lerr := s.overCredentialLimit(ctx, user, x.OrganizationID); lerr != nil {
		return nil, s.refuseCredential(ctx, c, x, in, "limit", lerr)
	}
	var keyID uuid.UUID
	var wrapped string
	var enc, ct []byte
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT s.key_id, k.wrapped_private, s.enc, s.ciphertext FROM credential_secrets s
			JOIN keystore_org_keys k ON k.id = s.key_id WHERE s.credential_id = $1`, id).Scan(&keyID, &wrapped, &enc, &ct)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.Conflict("no_secret", "This credential has no secret stored.")
	}
	if err != nil {
		return nil, err
	}
	action := ActionCredentialReveal
	if in.Purpose == "copy" {
		action = ActionCredentialCopy
	}
	rid := uuid.New().String()
	var secret []byte
	asked := false
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		e := credentialEvent(c, action, x, map[string]any{"requestId": rid, "reason": in.Reason})
		if err := s.audit.Write(ctx, tx, e); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO credential_reads (organization_id, user_id) VALUES ($1, $2)`, x.OrganizationID, user); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM credential_reads WHERE at < now() - interval '1 day'`); err != nil {
			return err
		}
		asked = true
		var kerr error
		secret, kerr = s.ks.ReadCredential(ctx, rid, id.String(), wrapped, credentialContext(x.OrganizationID, id, keyID), enc, ct)
		return kerr
	})
	if err != nil {
		clear(secret) // a failed commit discards the secret
		code, out := mapReadError(err)
		if code == CodeLimit {
			s.credentialLimitAlert(ctx, x.OrganizationID, "The keystore's own limit on credential reads was reached.", "keystore")
		}
		if asked {
			// The keystore may have logged a secret leaving: the record that
			// accounts for it carries the same request ID.
			werr := s.audit.Record(context.WithoutCancel(ctx), audit.Event{
				Actor: c.Actor, Action: action, Outcome: audit.Failure, OrganizationID: x.OrganizationID,
				TargetType: "credential", TargetID: id.String(), Details: map[string]any{"requestId": rid, "code": code},
			})
			s.warn("auditing a failed credential read", werr)
		}
		return nil, out
	}
	return &RevealResult{Secret: secret}, nil
}

// overCredentialLimit counts the reads that succeeded, per person and per
// organization, against the server's limits (20 in ten minutes, 200 in an
// hour), and when one is reached tells the organization's administrators and
// the Super Administrators once.
func (s *Service) overCredentialLimit(ctx context.Context, user, org uuid.UUID) error {
	now := s.now()
	var u, o int
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FILTER (WHERE user_id = $1 AND at > $3), count(*) FILTER (WHERE at > $4)
			FROM credential_reads WHERE organization_id = $2 AND at > $4`, user, org, now.Add(-CredUserWindow), now.Add(-CredOrgWindow)).Scan(&u, &o)
	})
	if err != nil {
		return err
	}
	switch {
	case u >= CredUserReads:
		s.credentialLimitAlert(ctx, org, "A person read credentials more often than the limit of 20 in ten minutes.", "user/"+user.String())
		return apperr.TooMany("credential_read_limit", "You read too many credentials in the last ten minutes. Try again in a few minutes.", CredUserWindow)
	case o >= CredOrgReads:
		s.credentialLimitAlert(ctx, org, "This organization's credentials were read more often than the limit of 200 in an hour.", "org")
		return apperr.TooMany("credential_read_limit", "Too many credentials of this organization were read in the last hour. Try again later.", CredOrgWindow)
	}
	return nil
}

// credentialLimitAlert raises the warning and sends the notice, once while
// the alert stays open.
func (s *Service) credentialLimitAlert(ctx context.Context, org uuid.UUID, detail, which string) {
	created, err := s.raiseAlert(context.WithoutCancel(ctx), &org, AlertCredentialLimit, "warning", org.String()+"/"+which, detail)
	s.warn("raising a credential-limit alert", err)
	if created {
		s.notifyAdmins(context.WithoutCancel(ctx), org, "A limit on credential reads was reached", detail)
	}
}
