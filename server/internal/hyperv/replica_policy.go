package hyperv

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Hyper-V wave 2 replicates over Kerberos and HTTP (port 80), which is not encrypted on the wire; certificate Replica is
// wave 3. An organization must therefore opt in with "allow unencrypted Hyper-V replica" (organizations.
// hyperv_allow_unencrypted_replica, off by default), and the server refuses replica_configure_host and replica_enable while
// it is off. WP-R calls CheckUnencryptedReplica from the operation preflight (CheckOperation) of both actions, in the job's
// transaction, so the refusal is the server's and never the console's.

// CodeUnencryptedReplicaRefused is the conflict code of a refusal.
const CodeUnencryptedReplicaRefused = "unencrypted_replica_refused"

// UnencryptedReplicaWarning is what the console shows, and the audit row carries as a note, when the setting is on and an
// unencrypted replica is set up anyway.
const UnencryptedReplicaWarning = "Replication over Kerberos uses HTTP and is not encrypted on the network."

// RequireUnencryptedReplicaAllowed is the pure rule: nil when the organization allows an unencrypted replica, otherwise the
// 409 that points at certificate Replica.
func RequireUnencryptedReplicaAllowed(allowed bool) error {
	if allowed {
		return nil
	}
	return apperr.Conflict(CodeUnencryptedReplicaRefused,
		"This organization does not allow unencrypted Hyper-V replication. Turn on \"Allow unencrypted Hyper-V replica and migration traffic\" in the "+
			"organization's settings, or wait for certificate-based Replica.")
}

// CheckUnencryptedReplica reads the organization's setting in tx and applies RequireUnencryptedReplicaAllowed. It is the one
// call a replica action that would use Kerberos/HTTP makes (replica_configure_host and replica_enable); an unknown
// organization is not found. The caller audits the allowed case with UnencryptedReplicaWarning.
func CheckUnencryptedReplica(ctx context.Context, tx pgx.Tx, org uuid.UUID) error {
	var allowed bool
	err := tx.QueryRow(ctx, `SELECT hyperv_allow_unencrypted_replica FROM organizations WHERE id = $1`, org).Scan(&allowed)
	if errors.Is(err, pgx.ErrNoRows) {
		return apperr.NotFound()
	}
	if err != nil {
		return err
	}
	return RequireUnencryptedReplicaAllowed(allowed)
}
