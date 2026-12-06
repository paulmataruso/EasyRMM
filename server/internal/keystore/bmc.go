package keystore

import (
	"context"
	"errors"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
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
// one use of a credential of kind bmc besides a person's reveal. It is
// ReadForJob for that kind (ADR-0098); the secret reaches the agent for the
// reading only.
func (s *Service) ReadForReader(ctx context.Context, c access.Caller, credential, reader uuid.UUID) (*BMCAccount, error) {
	j, err := s.ReadForJob(ctx, c, credential, []string{KindBMC}, "bmc_reader", map[string]any{"reader": reader.String()})
	if errors.Is(err, ErrWrongKind) {
		return nil, apperr.Conflict("not_a_controller_account", "Only an account of kind controller is opened for the reader.")
	}
	if err != nil {
		return nil, err
	}
	return &BMCAccount{Username: j.Username, Secret: j.Secret}, nil
}
