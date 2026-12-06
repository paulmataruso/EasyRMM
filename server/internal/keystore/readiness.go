package keystore

import (
	"context"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
)

// What the console is told about the keystore, for the pages that seal and
// show keys (the SSH tab, the SSH key library, the CA backups).
const (
	ReadinessReady = "ready"
	// ReadinessSealed: the keystore waits for its passphrase.
	ReadinessSealed = "sealed"
	// ReadinessRecoveryPending: unsealed, but its recovery check is not done.
	ReadinessRecoveryPending = "recovery_pending"
	ReadinessNotSetUp        = "not_set_up"
	ReadinessUnreachable     = "unreachable"
	// ReadinessSetUpAtHost: not set up, and the console does not take the
	// set-up (EASYRMM_KEYSTORE_CONSOLE_SETUP=off).
	ReadinessSetUpAtHost = "setup_at_host"
)

// Readiness says what the keystore can do for one organization's keys now.
type Readiness struct {
	State string `json:"state"`
	// OrgCredentialKey says the organization already has its credential key.
	OrgCredentialKey bool `json:"orgCredentialKey"`
	// CanSeal: a new secret can be sealed now. Sealing needs the
	// organization's key, not an open keystore; without the key it needs the
	// keystore ready to make it.
	CanSeal bool `json:"canSeal"`
	// CanOpen: a stored secret can be read now (a restore, a reveal).
	CanOpen bool `json:"canOpen"`
}

// ReadinessOf answers for an organization the caller can see.
func (s *Service) ReadinessOf(ctx context.Context, c access.Caller, org uuid.UUID) (*Readiness, error) {
	if _, _, err := s.credLevelOf(ctx, c, "organization", org); err != nil {
		return nil, err
	}
	out := &Readiness{State: ReadinessUnreachable}
	if s.ks != nil {
		st := s.CurrentStatus(ctx)
		switch {
		case st.State == StateUnavailable:
		case st.State == StateUninitialised && !st.ConsoleSetup:
			out.State = ReadinessSetUpAtHost
		case st.State == StateUninitialised:
			out.State = ReadinessNotSetUp
		case st.State == StateSealed:
			out.State = ReadinessSealed
		case st.State == StateUnsealed && st.RecoveryVerified:
			out.State = ReadinessReady
		default:
			out.State = ReadinessRecoveryPending
		}
	}
	key, err := s.loadCredentialKey(ctx, org)
	if err != nil {
		return nil, err
	}
	out.OrgCredentialKey = key != nil
	out.CanOpen = out.State == ReadinessReady
	out.CanSeal = out.OrgCredentialKey || out.CanOpen
	return out, nil
}
