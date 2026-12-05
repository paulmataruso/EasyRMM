package keystore

import (
	"context"
	"errors"
	"slices"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
)

// Sealing a secret to an organization's credential key needs the public half
// only, so it does not need the keystore to be open: the keystore opens a
// secret later, for a restore or a person's reveal. This file is how the
// system's own stores (SSH keys, CA backup passwords, an Enterprise Admin
// credential) put secrets in and keep them (WP-K).

// SealedSecret is a secret sealed to an organization's credential key. It is
// bound to the credential it was sealed for.
type SealedSecret struct {
	KeyID uuid.UUID
	Enc   []byte
	CT    []byte
}

// SealForSystem seals a secret that the system itself holds, such as a key
// it has just generated, to the organization's credential key for the
// credential ID given. It is for automatic behaviour, so the dev-scope guard
// answers first: an organization outside it gets nothing sealed. The caller
// wipes secret. An organization with no credential key yet gets one only
// while the keystore is ready; otherwise the error says the keystore must be
// open once.
func (s *Service) SealForSystem(ctx context.Context, c access.Caller, org, credential uuid.UUID, secret []byte) (*SealedSecret, error) {
	if !c.IsSystem() {
		return nil, apperr.Forbidden()
	}
	if !devscope.Allowed(org) {
		return nil, apperr.Conflict("outside_dev_scope", "This organization is outside the scope this server is limited to.")
	}
	if len(secret) == 0 || len(secret) > MaxKeySecretBytes {
		return nil, apperr.Invalid("secret", "A key holds at most 8,192 bytes.")
	}
	key, err := s.OrgCredentialKey(ctx, org)
	if err != nil {
		return nil, err
	}
	enc, ct, err := escrowcrypto.SealRaw(key.Public, credentialContext(org, credential, key.ID).crypto().Info(), secret)
	if err != nil {
		return nil, err
	}
	return &SealedSecret{KeyID: key.ID, Enc: enc, CT: ct}, nil
}

// SealedCredential is a credential whose secret was sealed before it got
// here: on a computer for the key it generated, or by SealForSystem. ID is
// the credential ID the secret was sealed for.
type SealedCredential struct {
	ID       uuid.UUID
	Org      uuid.UUID
	Site     *uuid.UUID
	Name     string
	Kind     string
	Username string
	Notes    string
	Sealed   SealedSecret
	// Details are added to the audit record: IDs and counts, never a secret
	// or a name.
	Details map[string]any
}

// StoreSealedCredential stores a credential with its already sealed secret.
// It refuses a secret sealed to a key that is not the organization's active
// credential key, which happens when the key was rotated after the job began:
// the job runs again with the new key (conflict "key_rotated"). The check and
// the insert are one transaction, holding the key row so that a rotation
// cannot slip between them. The system may store any kind; a person needs the
// kind's reveal right at the credential's level.
func (s *Service) StoreSealedCredential(ctx context.Context, c access.Caller, in SealedCredential) (*Credential, error) {
	if !slices.Contains(CredentialKinds, in.Kind) {
		return nil, apperr.Invalid("kind", "This kind of credential does not exist.")
	}
	where := credLevel(in.Org, in.Site)
	if !c.IsSystem() {
		if c.Principal == nil {
			return nil, apperr.Forbidden()
		}
		if err := c.Require(revealPermission(in.Kind), where); err != nil {
			return nil, err
		}
	}
	name, username, notes := in.Name, in.Username, in.Notes
	if err := checkCredential(&name, &in.Kind, &username, nil, &notes); err != nil {
		return nil, err
	}
	if in.ID == uuid.Nil || len(in.Sealed.Enc) != escrowcrypto.EncSize ||
		len(in.Sealed.CT) < 17 || len(in.Sealed.CT) > MaxSecretFor(in.Kind)+16 || utf8.RuneCountInString(name) == 0 {
		return nil, apperr.Invalid("secret", "The sealed key is not valid.")
	}
	x := &Credential{ID: in.ID, OrganizationID: in.Org, SiteID: in.Site}
	details := map[string]any{"kind": in.Kind, "sealed": "on_host"}
	for k, v := range in.Details {
		details[k] = v
	}
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var active uuid.UUID
		err := tx.QueryRow(ctx, `SELECT id FROM keystore_org_keys
			WHERE id = $1 AND organization_id = $2 AND purpose = 'credential' AND state = 'active' FOR SHARE`, in.Sealed.KeyID, in.Org).Scan(&active)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.Conflict("key_rotated", "The organization's key changed while this was made. Try again.")
		}
		if err != nil {
			return err
		}
		if in.Site != nil {
			var n int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM sites WHERE id = $1 AND organization_id = $2`, *in.Site, in.Org).Scan(&n); err != nil {
				return err
			}
			if n == 0 {
				return apperr.NotFound()
			}
		}
		if _, err := tx.Exec(ctx, `INSERT INTO credentials (id, organization_id, site_id, name, kind, username, url, notes, created_by, updated_by, secret_set_at)
			VALUES ($1, $2, $3, $4, $5, $6, '', $7, $8, $8, now())`, in.ID, in.Org, in.Site, name, in.Kind, username, notes, c.Actor.Label); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO credential_secrets (credential_id, organization_id, key_id, enc, ciphertext) VALUES ($1, $2, $3, $4, $5)`,
			in.ID, in.Org, in.Sealed.KeyID, in.Sealed.Enc, in.Sealed.CT); err != nil {
			return err
		}
		if err := writeCredentialTerms(ctx, tx, x, name); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, credentialEvent(c, ActionCredentialCreate, x, details))
	})
	if err != nil {
		return nil, err
	}
	return s.GetCredential(ctx, c, in.ID)
}
