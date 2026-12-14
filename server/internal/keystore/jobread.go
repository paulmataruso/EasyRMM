package keystore

import (
	"context"
	"errors"
	"slices"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// JobSecret is a credential's secret, opened for one job. Wipe it when done.
type JobSecret struct {
	OrganizationID uuid.UUID
	SiteID         *uuid.UUID
	Kind           string
	Username       string
	Secret         []byte
}

// Wipe zeroes the secret.
func (j *JobSecret) Wipe() {
	if j != nil {
		clear(j.Secret)
	}
}

// ErrWrongKind is returned by ReadForJob when the credential is not of a kind
// the job may open.
var ErrWrongKind = errors.New("keystore: the credential is not of a kind this job opens")

// ReadForJob opens a stored secret for a job the system runs: the BMC reader,
// a restore that puts a key back on a computer, a CA backup's password. It is
// the one way a secret leaves the keystore for a job, so it is narrow:
//
//   - only the system caller may use it;
//   - the credential must be of one of the kinds the job names, so a job
//     cannot be made to open another kind of secret;
//   - the keystore must be ready, since the keystore opens the secret;
//   - each opening is an audit record (credential.reveal by the system, with
//     the purpose and the details the job gives) written in the transaction
//     that asks the keystore, as a person's reveal is, and the record that
//     accounts for a failure carries the same request ID.
//
// purpose is a short fixed word such as "bmc_reader"; details hold ids only,
// never a secret or a name. The caller sends the secret to the agent as a
// Secret parameter and wipes it.
func (s *Service) ReadForJob(ctx context.Context, c access.Caller, credential uuid.UUID, kinds []string, purpose string, details map[string]any) (*JobSecret, error) {
	return s.readForJob(ctx, nil, c, credential, kinds, purpose, details)
}

// ReadForJobTx is ReadForJob for a caller that is already inside a transaction (a winmod action's Prepare runs in
// the transaction that creates the job). The audit row is written in the caller's transaction, so it commits or
// rolls back with the job and the secret it describes. ReadForJob must not be used there: the caller's transaction
// may already hold the audit chain's lock (a record written earlier in it), and a second transaction that appends
// to the chain would wait for its own caller until the statement timeout.
//
// When the read fails, the failure record cannot be written in the caller's transaction (it rolls back with the
// error) nor waited for (the caller holds the chain's lock), so it is appended once that transaction has ended.
func (s *Service) ReadForJobTx(ctx context.Context, tx pgx.Tx, c access.Caller, credential uuid.UUID, kinds []string, purpose string, details map[string]any) (*JobSecret, error) {
	if tx == nil {
		return nil, errors.New("keystore: ReadForJobTx needs a transaction")
	}
	return s.readForJob(ctx, tx, c, credential, kinds, purpose, details)
}

func (s *Service) readForJob(ctx context.Context, outer pgx.Tx, c access.Caller, credential uuid.UUID, kinds []string, purpose string, details map[string]any) (*JobSecret, error) {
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
		return nil, apperr.Conflict("no_secret", "This credential has no secret stored.")
	}
	if err != nil {
		return nil, err
	}
	if !slices.Contains(kinds, x.Kind) {
		return nil, ErrWrongKind
	}
	rid := uuid.New().String()
	d := map[string]any{"requestId": rid, "purpose": purpose}
	for k, v := range details {
		if k != "requestId" && k != "purpose" {
			d[k] = v
		}
	}
	var secret []byte
	open := func(tx pgx.Tx) error {
		if err := s.audit.Write(ctx, tx, credentialEvent(c, ActionCredentialReveal, &x, d)); err != nil {
			return err
		}
		var kerr error
		secret, kerr = s.ks.ReadCredential(ctx, rid, credential.String(), wrapped, credentialContext(x.OrganizationID, credential, keyID), enc, ct)
		return kerr
	}
	if outer != nil {
		err = open(outer)
	} else {
		err = s.db.InTx(ctx, database.System, open)
	}
	if err != nil {
		clear(secret)
		failure := audit.Event{
			Actor: c.Actor, Action: ActionCredentialReveal, Outcome: audit.Failure, OrganizationID: x.OrganizationID,
			TargetType: "credential", TargetID: credential.String(), Details: map[string]any{"requestId": rid, "purpose": purpose},
		}
		record := func() {
			s.warn("auditing a failed job read of a credential", s.audit.Record(context.WithoutCancel(ctx), failure))
		}
		if outer != nil {
			go record() // waits for the caller's transaction (and its hold on the chain) to end
		} else {
			record()
		}
		_, out := mapReadError(err)
		return nil, out
	}
	return &JobSecret{OrganizationID: x.OrganizationID, SiteID: x.SiteID, Kind: x.Kind, Username: x.Username, Secret: secret}, nil
}
