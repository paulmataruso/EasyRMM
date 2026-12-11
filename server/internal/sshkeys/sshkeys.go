// Package sshkeys is an organization's SSH key library (ADR-0102, package
// S2b): keys made here or imported, each kept as a public record and, when
// it has a private half, as a sealed keystore credential of kind ssh_key.
//
// A private key never appears in the database, a log, a job or the audit in
// plain text. It is made in memory, sealed to the organization's credential
// key at once (which works while the keystore is sealed) and wiped. Showing
// or downloading it goes through the keystore's reveal: the right to harden
// at the organization, step-up, a typed confirm, a stated reason and the
// reveal limits, each an audit record.
package sshkeys

import (
	"context"
	"errors"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The audit actions. Details hold IDs, fingerprints and types, never a key.
const (
	ActionGenerate = "ssh_key.generate"
	ActionImport   = "ssh_key.import"
	ActionRename   = "ssh_key.rename"
	ActionDelete   = "ssh_key.delete"
	ActionShow     = "ssh_key.show"
	ActionDownload = "ssh_key.download"
	ActionDeploy   = "ssh_key.deploy"
)

const (
	nameMax    = 80
	commentMax = 80
	reasonMax  = keystore.CredReasonMax
)

var linuxUser = regexp.MustCompile(`^[a-z_][a-z0-9_-]{0,31}$`)

// Keystore is what the library needs of the keystore service.
type Keystore interface {
	SealForSystem(ctx context.Context, c access.Caller, org, credential uuid.UUID, secret []byte) (*keystore.SealedSecret, error)
	StoreSealedCredential(ctx context.Context, c access.Caller, in keystore.SealedCredential) (*keystore.Credential, error)
	RevealCredential(ctx context.Context, c access.Caller, id uuid.UUID, in keystore.RevealInput) (*keystore.RevealResult, error)
}

// StepUp is httpapi.Sessions' VerifyStepUp (ADR-0055).
type StepUp interface {
	VerifyStepUp(ctx context.Context) error
}

// Deployer puts one public key line into a user's authorized_keys on a
// computer (the linux_ssh module's authkey_add action) and returns the job.
// The module checks the computer's own rules (change lock, guards).
type Deployer interface {
	AddAuthorizedKey(ctx context.Context, c access.Caller, deviceID uuid.UUID, user, line string) (job uuid.UUID, err error)
}

// Service is the library.
type Service struct {
	db       *database.DB
	audit    *audit.Logger
	ks       Keystore
	stepUp   StepUp
	deployer Deployer
}

// New builds the library. The step-up check and the deployer are set after.
func New(db *database.DB, auditLog *audit.Logger, ks Keystore) *Service {
	return &Service{db: db, audit: auditLog, ks: ks}
}

// SetStepUp sets the step-up check that delete needs. Reveal asks the
// keystore, which holds its own copy.
func (s *Service) SetStepUp(v StepUp) { s.stepUp = v }

// SetDeployer sets how a key reaches a computer.
func (s *Service) SetDeployer(d Deployer) { s.deployer = d }

// Key is a library entry. It never carries the private key.
type Key struct {
	ID             uuid.UUID `json:"id"`
	OrganizationID uuid.UUID `json:"organizationId"`
	Name           string    `json:"name"`
	KeyType        string    `json:"keyType"`
	Bits           int       `json:"bits"`
	Fingerprint    string    `json:"fingerprint"`
	PublicKey      string    `json:"publicKey"`
	Comment        string    `json:"comment"`
	Origin         string    `json:"origin"`
	// HasPrivate says a sealed private key is kept.
	HasPrivate bool      `json:"hasPrivate"`
	CreatedBy  string    `json:"createdBy"`
	CreatedAt  time.Time `json:"createdAt"`
	UpdatedAt  time.Time `json:"updatedAt"`

	credentialID *uuid.UUID
}

// AuthorizedLine is the line for an authorized_keys file.
func (k *Key) AuthorizedLine() string {
	if k.Comment == "" {
		return k.PublicKey
	}
	return k.PublicKey + " " + k.Comment
}

const keyColumns = `id, organization_id, name, key_type, bits, fingerprint_sha256, public_key, comment, origin,
	credential_id, created_by, created_at, updated_at`

func scanKey(row pgx.Row) (Key, error) {
	var k Key
	err := row.Scan(&k.ID, &k.OrganizationID, &k.Name, &k.KeyType, &k.Bits, &k.Fingerprint, &k.PublicKey, &k.Comment, &k.Origin,
		&k.credentialID, &k.CreatedBy, &k.CreatedAt, &k.UpdatedAt)
	k.HasPrivate = k.credentialID != nil
	return k, err
}

// manage checks the right to manage the library at an organization.
func manage(c access.Caller, org uuid.UUID) error {
	if c.IsSystem() || c.Principal == nil {
		return apperr.Forbidden()
	}
	return c.Require(rbac.PermDeviceHarden, rbac.Org(org))
}

// load reads one entry the caller can see, and checks the right.
func (s *Service) load(ctx context.Context, c access.Caller, id uuid.UUID) (*Key, error) {
	if c.IsSystem() || c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	var k Key
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		k, err = scanKey(tx.QueryRow(ctx, `SELECT `+keyColumns+` FROM ssh_library_keys WHERE id = $1`, id))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := manage(c, k.OrganizationID); err != nil {
		return nil, err
	}
	return &k, nil
}

// List returns the organization's keys.
func (s *Service) List(ctx context.Context, c access.Caller, org uuid.UUID) ([]Key, error) {
	if err := manage(c, org); err != nil {
		return nil, err
	}
	out := []Key{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+keyColumns+` FROM ssh_library_keys WHERE organization_id = $1 ORDER BY lower(name)`, org)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			k, err := scanKey(rows)
			if err != nil {
				return err
			}
			out = append(out, k)
		}
		return rows.Err()
	})
	return out, err
}

// GenerateInput asks for a new key pair.
type GenerateInput struct {
	Name    string `json:"name"`
	Type    string `json:"type"`
	Bits    int    `json:"bits"`
	Comment string `json:"comment"`
}

// ImportInput brings in a key: a private key (kept sealed) or a public key
// alone. Exactly one is given.
type ImportInput struct {
	Name       string `json:"name"`
	PrivateKey string `json:"privateKey"`
	PublicKey  string `json:"publicKey"`
	Comment    string `json:"comment"`
}

func cleanName(name string) (string, error) {
	name = docs.CleanLine(name)
	if name == "" || utf8.RuneCountInString(name) > nameMax {
		return "", apperr.Invalid("name", "Give the key a name of at most 80 characters.")
	}
	return name, nil
}

func cleanComment(c string) (string, error) {
	c = docs.CleanLine(c)
	if utf8.RuneCountInString(c) > commentMax {
		return "", apperr.Invalid("comment", "A comment is at most 80 characters.")
	}
	return c, nil
}

// Generate makes a key pair, seals the private half and stores both. It
// works while the keystore is sealed, once the organization has its key.
func (s *Service) Generate(ctx context.Context, c access.Caller, org uuid.UUID, in GenerateInput) (*Key, error) {
	if err := manage(c, org); err != nil {
		return nil, err
	}
	name, err := cleanName(in.Name)
	if err != nil {
		return nil, err
	}
	comment, err := cleanComment(in.Comment)
	if err != nil {
		return nil, err
	}
	m, err := generate(strings.ToLower(in.Type), in.Bits, comment)
	if err != nil {
		return nil, err
	}
	defer clear(m.private)
	return s.add(ctx, c, org, name, comment, "generated", ActionGenerate, m)
}

// Import adds a key. A private key is sealed at once; a public key is kept
// as it is.
func (s *Service) Import(ctx context.Context, c access.Caller, org uuid.UUID, in ImportInput) (*Key, error) {
	if err := manage(c, org); err != nil {
		return nil, err
	}
	name, err := cleanName(in.Name)
	if err != nil {
		return nil, err
	}
	comment, err := cleanComment(in.Comment)
	if err != nil {
		return nil, err
	}
	havePriv, havePub := strings.TrimSpace(in.PrivateKey) != "", strings.TrimSpace(in.PublicKey) != ""
	var m *material
	switch {
	case havePriv == havePub:
		return nil, apperr.Invalid("privateKey", "Give a private key or a public key, not both and not neither.")
	case havePriv:
		m, err = parsePrivate(in.PrivateKey, comment)
		if err != nil {
			return nil, err
		}
		defer clear(m.private)
	default:
		var line string
		m, line, err = parsePublic(in.PublicKey)
		if err != nil {
			return nil, err
		}
		if comment == "" {
			if comment, err = cleanComment(line); err != nil {
				comment = ""
			}
		}
	}
	return s.add(ctx, c, org, name, comment, "imported", ActionImport, m)
}

// add stores a key: the sealed credential first, then the record. If the
// record cannot be added the credential is taken out again.
func (s *Service) add(ctx context.Context, c access.Caller, org uuid.UUID, name, comment, origin, action string, m *material) (*Key, error) {
	if taken, err := s.taken(ctx, c, org, m.fingerprint, name); err != nil {
		return nil, err
	} else if taken {
		return nil, dupError()
	}
	id := uuid.New()
	var cred *uuid.UUID
	if m.private != nil {
		sys := access.System("ssh_key_library")
		credID := uuid.New()
		sealed, err := s.ks.SealForSystem(ctx, sys, org, credID, m.private)
		if err != nil {
			return nil, err
		}
		stored, err := s.ks.StoreSealedCredential(ctx, sys, keystore.SealedCredential{
			ID: credID, Org: org, Name: "SSH key " + m.fingerprint, Kind: keystore.KindSSHKey, Sealed: *sealed,
			Details: map[string]any{"purpose": "ssh_key_library", "fingerprint": m.fingerprint, "libraryKeyId": id.String()},
		})
		if err != nil {
			return nil, err
		}
		cred = &stored.ID
	}
	var k Key
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		k, err = scanKey(tx.QueryRow(ctx, `INSERT INTO ssh_library_keys (id, organization_id, name, key_type, bits, fingerprint_sha256,
				public_key, comment, origin, credential_id, created_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) RETURNING `+keyColumns,
			id, org, name, m.keyType, m.bits, m.fingerprint, m.public, comment, origin, cred, c.Actor.Label))
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.event(c, action, &k, map[string]any{
			"keyType": k.KeyType, "bits": k.Bits, "fingerprint": k.Fingerprint, "hasPrivate": k.HasPrivate,
		}))
	})
	if err != nil {
		if cred != nil {
			s.dropCredential(ctx, *cred)
		}
		if isUnique(err) {
			return nil, dupError()
		}
		return nil, err
	}
	return &k, nil
}

func dupError() error {
	return apperr.Conflict("duplicate_key", "This organization already has a key with this fingerprint or this name.")
}

func isUnique(err error) bool {
	var pe interface{ SQLState() string }
	return errors.As(err, &pe) && pe.SQLState() == "23505"
}

// taken says whether the fingerprint or the name is already in the library,
// so that a private key is not sealed for nothing.
func (s *Service) taken(ctx context.Context, c access.Caller, org uuid.UUID, fingerprint, name string) (bool, error) {
	var n int
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM ssh_library_keys WHERE organization_id = $1
			AND (fingerprint_sha256 = $2 OR lower(name) = lower($3))`, org, fingerprint, name).Scan(&n)
	})
	return n > 0, err
}

// dropCredential takes back a credential stored for a key whose record could
// not be added. It runs as the system, since the person's request is over.
func (s *Service) dropCredential(ctx context.Context, id uuid.UUID) {
	_ = s.db.InTx(context.WithoutCancel(ctx), database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM credentials WHERE id = $1 AND kind = $2`, id, keystore.KindSSHKey)
		return err
	})
}

func (s *Service) event(c access.Caller, action string, k *Key, d map[string]any) audit.Event {
	if d == nil {
		d = map[string]any{}
	}
	d["fingerprint"] = k.Fingerprint
	return audit.Event{
		Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: k.OrganizationID,
		TargetType: "ssh_key", TargetID: k.ID.String(), Details: d,
	}
}

// Rename changes a key's name.
func (s *Service) Rename(ctx context.Context, c access.Caller, id uuid.UUID, name string) (*Key, error) {
	k, err := s.load(ctx, c, id)
	if err != nil {
		return nil, err
	}
	name, err = cleanName(name)
	if err != nil {
		return nil, err
	}
	var out Key
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		out, err = scanKey(tx.QueryRow(ctx, `UPDATE ssh_library_keys SET name = $2 WHERE id = $1 RETURNING `+keyColumns, id, name))
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.event(c, ActionRename, k, nil))
	})
	if isUnique(err) {
		return nil, dupError()
	}
	if err != nil {
		return nil, err
	}
	return &out, nil
}

// Delete removes a key, and its sealed private half. It needs step-up and
// the key's name typed back.
func (s *Service) Delete(ctx context.Context, c access.Caller, id uuid.UUID, confirm string) error {
	k, err := s.load(ctx, c, id)
	if err != nil {
		return err
	}
	if s.stepUp == nil {
		return apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return err
	}
	if confirm != k.Name {
		return apperr.Invalid("confirm", "Type the key's name to confirm.")
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if k.credentialID != nil {
			if _, err := tx.Exec(ctx, `DELETE FROM credentials WHERE id = $1 AND kind = $2`, *k.credentialID, keystore.KindSSHKey); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM ssh_library_keys WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.event(c, ActionDelete, k, map[string]any{"hadPrivate": k.HasPrivate}))
	})
}

// RevealInput asks to see or download the private key. Confirm is the key's
// name, typed back.
type RevealInput struct {
	Reason  string `json:"reason"`
	Confirm string `json:"confirm"`
	// Download is true for a file, false for the text shown on screen.
	Download bool `json:"download"`
}

// Revealed is a private key. Wipe it when done.
type Revealed struct {
	Secret   []byte
	Filename string
	Key      *Key
}

// Wipe zeroes the key.
func (r *Revealed) Wipe() {
	if r != nil {
		clear(r.Secret)
	}
}

// Reveal opens the private key for a person: the right to harden at the
// organization, the name typed back, and then the keystore's own checks
// (step-up, the reason, the limits, the audit record of the reveal). A
// second record says it was a download.
func (s *Service) Reveal(ctx context.Context, c access.Caller, id uuid.UUID, in RevealInput) (*Revealed, error) {
	k, err := s.load(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if !k.HasPrivate {
		return nil, apperr.Conflict("no_private_key", "Only the public key is kept for this entry.")
	}
	if in.Confirm != k.Name {
		return nil, apperr.Invalid("confirm", "Type the key's name to confirm.")
	}
	in.Reason = docs.CleanLine(in.Reason)
	if in.Reason == "" || utf8.RuneCountInString(in.Reason) > reasonMax {
		return nil, apperr.Invalid("reason", "Say why you need it, in at most 200 characters.")
	}
	res, err := s.ks.RevealCredential(ctx, c, *k.credentialID, keystore.RevealInput{Purpose: "reveal", Reason: in.Reason})
	if err != nil {
		return nil, err
	}
	action := ActionShow
	if in.Download {
		action = ActionDownload
	}
	e := s.event(c, action, k, map[string]any{"credentialId": k.credentialID.String()})
	if werr := s.audit.Record(context.WithoutCancel(ctx), e); werr != nil {
		res.Wipe() // nothing leaves without its record
		return nil, werr
	}
	return &Revealed{Secret: res.Secret, Filename: filename(k.KeyType), Key: k}, nil
}

// DeployInput names the computer and the account to add the key to.
type DeployInput struct {
	DeviceID  uuid.UUID `json:"deviceId"`
	LinuxUser string    `json:"linuxUser"`
}

// Deploy adds the public key to a user's authorized_keys on one computer. It
// sends the public line only. The computer must be in the key's organization
// and the caller must hold the right to harden it.
func (s *Service) Deploy(ctx context.Context, c access.Caller, id uuid.UUID, in DeployInput) (job uuid.UUID, err error) {
	k, err := s.load(ctx, c, id)
	if err != nil {
		return uuid.Nil, err
	}
	if !linuxUser.MatchString(in.LinuxUser) {
		return uuid.Nil, apperr.Invalid("linuxUser", "Give an account name such as admin.")
	}
	if s.deployer == nil {
		return uuid.Nil, apperr.Unavailable("ssh_not_available", "Adding keys to computers is not available on this server.")
	}
	var org, site uuid.UUID
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, in.DeviceID).Scan(&org, &site)
	})
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && org != k.OrganizationID) {
		return uuid.Nil, apperr.NotFound()
	}
	if err != nil {
		return uuid.Nil, err
	}
	if err := c.Require(rbac.PermDeviceHarden, rbac.Site(org, site)); err != nil {
		return uuid.Nil, err
	}
	// A key that opens a computer is an access change: the second factor first, as for a delete.
	if s.stepUp == nil {
		return uuid.Nil, apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return uuid.Nil, err
	}
	job, err = s.deployer.AddAuthorizedKey(ctx, c, in.DeviceID, in.LinuxUser, k.AuthorizedLine())
	if err != nil {
		return uuid.Nil, err
	}
	e := s.event(c, ActionDeploy, k, map[string]any{"jobId": job.String(), "linuxUser": in.LinuxUser})
	e.DeviceID, e.SiteID = in.DeviceID, site
	if werr := s.audit.Record(context.WithoutCancel(ctx), e); werr != nil {
		return job, werr
	}
	return job, nil
}
