package easypatch

import (
	"context"
	"strings"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A forced restart (ADR-0030, amended 2026-12-03). It restarts chosen
// computers now, whether or not a restart is pending and whatever the patch
// policy's restart schedule says. It is for the day a computer must come back
// up (a hung service, a driver that only loads at boot), so it has its own
// permission (patch.force_restart), needs a reason and a confirmation, and has
// its own audit record. It is not silent: people signed in get the same
// on-screen countdown as a policy's restarts (1 to 60 minutes, 5 by default),
// and the restart is never "at once". Servers still need to be ticked by name.

// ForceRestartInput chooses the devices of a forced restart.
type ForceRestartInput struct {
	DeviceIDs []uuid.UUID `json:"deviceIds"`
	// CountdownMinutes is how long people signed in see the warning (1-60;
	// 5 by default).
	CountdownMinutes *int   `json:"countdownMinutes"`
	Reason           string `json:"reason"`
	// Confirm says the person confirmed the restart.
	Confirm        bool        `json:"confirm"`
	ConfirmServers []uuid.UUID `json:"confirmServers"`
}

// ForceRestart restarts the devices now, outside the patch policy.
func (s *Service) ForceRestart(ctx context.Context, c access.Caller, in ForceRestartInput) (ActionResult, error) {
	in.Reason = strings.TrimSpace(in.Reason)
	f := apperr.Fields{}
	f.Check(in.Confirm, "confirm", "Confirm that these computers restart now.")
	f.Check(in.Reason != "", "reason", "Say why they restart now.")
	f.Check(len([]rune(in.Reason)) <= maxReason, "reason", "Keep the reason under 500 characters.")
	if err := f.Err(); err != nil {
		return ActionResult{}, err
	}
	in.DeviceIDs = dedupe(in.DeviceIDs)
	for _, id := range in.DeviceIDs {
		if _, err := s.device(ctx, c, id, rbac.PermPatchForceRestart); err != nil {
			return ActionResult{}, err
		}
	}
	r := RestartInput{
		Targets:        Targets{DeviceIDs: in.DeviceIDs},
		RestartOptions: RestartOptions{Mode: "Countdown", Condition: conditionAlways, CountdownMinutes: in.CountdownMinutes},
		ConfirmServers: in.ConfirmServers,
	}
	return s.restart(ctx, c, r, "patch.force_restart", map[string]any{"reason": in.Reason, "outsidePolicy": true}, true)
}
