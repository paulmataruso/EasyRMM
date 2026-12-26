package winmod

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
)

// OperationDevice is the computer an operation runs on, as the job's transaction resolved it.
type OperationDevice struct {
	ID, Org, Site uuid.UUID
	Name          string
	// Accepts is what its agent last said it accepts.
	Accepts []string
}

// OperationRequest is one request of an operation action, a control action or an action that deletes files, in the
// transaction that creates its job.
type OperationRequest struct {
	Caller access.Caller
	Device OperationDevice
	Action Action
	// Params are the validated parameters, in their canonical forms, without secrets and without server-only ones.
	Params map[string]any
	// Acks are the extra confirmations the person gave beyond the typed one.
	Acks []string
}

// OperationCheck is what the gate decided for a request.
type OperationCheck struct {
	// Inject are the server-only parameters to add after validation and before signing.
	Inject map[string]any
	// StepUp makes the request need a step-up, as a destructive action does.
	StepUp bool
	// Data is what the gate keeps for its RecordOperation.
	Data any
	// Secrets are values the job carries sealed apart, placed in its parameters at delivery only and never kept with
	// them or audited, by name (a guardian copy's envelope, ADR-0115 section 8.5). The names follow the job secrets'
	// rule: a letter, then letters, digits and underscores.
	Secrets map[string]string
}

// OperationGate is the Hyper-V module's failure-safety gate (ADR-0099 section 14): it runs in the transaction that
// creates a job of an operation action. CheckOperation is the preflight (it refuses before any job exists) and
// RecordOperation writes the operation's record, in the same transaction, so a failed step-up leaves nothing.
//
// AuthorizeSwitchOverPeer is the one check that runs outside the job's transaction: a replica switch-over has the server
// take its OWN read of the primary before the job exists (ADR-0117 F1), and this authorizes the caller to act on that
// primary (it is in the device's organization and the caller holds the action's permission at its site) so the read is
// never dispatched for a request the gate would refuse as unauthorized. It is a no-op for any non-two-host action.
type OperationGate interface {
	CheckOperation(ctx context.Context, tx pgx.Tx, req OperationRequest) (OperationCheck, error)
	RecordOperation(ctx context.Context, tx pgx.Tx, req OperationRequest, chk OperationCheck, job uuid.UUID) error
	AuthorizeSwitchOverPeer(ctx context.Context, tx pgx.Tx, req OperationRequest) error
}
