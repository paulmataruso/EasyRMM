package keystore

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// BMCAccount is a management controller's account, opened for one reading
// (ADR-0098). Wipe it when done.
type BMCAccount struct {
	Username string
	Secret   []byte
}

// Wipe zeroes the secret.
func (a *BMCAccount) Wipe() {
	if a != nil {
		clear(a.Secret)
	}
}

// ReadForReader opens the account of a controller for the BMC reader job: the
// one use of a credential of kind bmc besides a person's reveal. Only the
// system caller may use it, only a credential of kind bmc is opened, and each
// opening is an audit record (credential.reveal by the system, with the
// reader's device) written in the transaction that asks the keystore, as a
// person's reveal is. The secret reaches the agent for the reading only.
func (s *Service) ReadForReader(ctx context.Context, c access.Caller, credential, reader uuid.UUID) (*BMCAccount, error) {
	if !c.IsSystem() {
		return nil, apperr.Forbidden()
	}
	if s.ks == nil {
		return nil, apperr.Unavailable("keystore_unavailable", "The keystore cannot be reached.")
	}
	if err := s.ready(ctx); err != nil {
		return nil, unavailableErr(err)
	}
	var (
		x       Credential
		keyID   uuid.UUID
		wrapped string
		enc, ct []byte
	)
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		x, err = scanCredential(tx.QueryRow(ctx, `SELECT `+recordColumns+` FROM credentials c WHERE c.id = $1`, credential))
		if err != nil {
			return err
		}
		return tx.QueryRow(ctx, `SELECT s.key_id, k.wrapped_private, s.enc, s.ciphertext FROM credential_secrets s
			JOIN keystore_org_keys k ON k.id = s.key_id WHERE s.credential_id = $1`, credential).Scan(&keyID, &wrapped, &enc, &ct)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.Conflict("no_secret", "This controller's account has no secret stored.")
	}
	if err != nil {
		return nil, err
	}
	if x.Kind != KindBMC {
		return nil, apperr.Conflict("not_a_controller_account", "Only an account of kind controller is opened for the reader.")
	}
	rid := uuid.New().String()
	var secret []byte
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		e := credentialEvent(c, ActionCredentialReveal, &x, map[string]any{"requestId": rid, "purpose": "bmc_reader", "reader": reader.String()})
		if err := s.audit.Write(ctx, tx, e); err != nil {
			return err
		}
		var kerr error
		secret, kerr = s.ks.ReadCredential(ctx, rid, credential.String(), wrapped, credentialContext(x.OrganizationID, credential, keyID), enc, ct)
		return kerr
	})
	if err != nil {
		clear(secret)
		werr := s.audit.Record(context.WithoutCancel(ctx), audit.Event{
			Actor: c.Actor, Action: ActionCredentialReveal, Outcome: audit.Failure, OrganizationID: x.OrganizationID,
			TargetType: "credential", TargetID: credential.String(), Details: map[string]any{"requestId": rid, "purpose": "bmc_reader"},
		})
		s.warn("auditing a failed controller account read", werr)
		_, out := mapReadError(err)
		return nil, out
	}
	return &BMCAccount{Username: x.Username, Secret: secret}, nil
}
