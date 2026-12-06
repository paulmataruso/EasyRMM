package easypatch

import (
	"context"
	"errors"
	"slices"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// HoldChecker says which computers a Hyper-V operation holds (ADR-0099 section 14, rule 4): no restart of EasyPatch's, after
// an install or from the console, goes to a computer that is held. *hyperv.Service is the one implementation.
type HoldChecker interface {
	HeldDevices(ctx context.Context, ids []uuid.UUID) (map[uuid.UUID]bool, error)
}

// SetHoldChecker gives the service the Hyper-V hold. Without it nothing is held.
func (s *Service) SetHoldChecker(h HoldChecker) { s.holds = h }

// holdWait is what a restart after an install says while a Hyper-V operation holds the computer.
const holdWait = "A Hyper-V operation is running on this computer, so it is not restarted yet. The restart goes ahead when the operation ends."

// heldDevices says which of the devices a Hyper-V operation holds. A hold that cannot be read is an error, never "not held".
func (s *Service) heldDevices(ctx context.Context, ids ...uuid.UUID) (map[uuid.UUID]bool, error) {
	if s.holds == nil || len(ids) == 0 {
		return map[uuid.UUID]bool{}, nil
	}
	return s.holds.HeldDevices(ctx, ids)
}

// refuseHeld refuses a console restart of computers a Hyper-V operation holds: 409 hyperv_hold.
func (s *Service) refuseHeld(ctx context.Context, devices []deviceRow) error {
	ids := make([]uuid.UUID, 0, len(devices))
	for _, d := range devices {
		ids = append(ids, d.id)
	}
	held, err := s.heldDevices(ctx, ids...)
	if err != nil {
		return err
	}
	var names []string
	for _, d := range devices {
		if held[d.id] {
			names = append(names, d.name)
		}
	}
	if len(names) == 0 {
		return nil
	}
	return apperr.Conflict("hyperv_hold", "A Hyper-V operation is running on "+strings.Join(names, ", ")+", so it cannot be restarted now. Restart it when the operation ends, or release the hold in the Hyper-V Tasks section.")
}

// HoldCapability says whether the device has a linked EasyPatch agent, and whether that agent waits for Hyper-V operations
// (it lists AgentHoldsForHyperV). An engine that cannot be asked answers linked, not holding: the safer reading.
func (s *Service) HoldCapability(ctx context.Context, device uuid.UUID) (linked, holds bool, err error) {
	x, ok, err := s.hyperVEndpoint(ctx, device)
	if err != nil || !ok {
		return false, false, err
	}
	_, cl, err := s.operable(ctx)
	if err != nil || cl == nil {
		return true, false, nil //nolint:nilerr // an engine that cannot be asked is a host whose agent is not known to wait
	}
	e, err := cl.Endpoint(s.as(ctx, access.System("hyperv"), RoleReadOnly, x.org), x.endpoint)
	if err != nil {
		s.noteError(err)
		return true, false, nil //nolint:nilerr // as above
	}
	return true, slices.Contains(e.AgentCapabilities, AgentHoldsForHyperV), nil
}

// RestartActive says whether the patching engine has a restart job of the device that is still to run or running.
func (s *Service) RestartActive(ctx context.Context, device uuid.UUID) (bool, error) {
	x, ok, err := s.hyperVEndpoint(ctx, device)
	if err != nil || !ok {
		return false, err
	}
	_, cl, err := s.operable(ctx)
	if err != nil || cl == nil {
		return false, nil //nolint:nilerr // no engine, no engine restart
	}
	endpoint := x.endpoint
	p, err := cl.Jobs(s.as(ctx, access.System("hyperv"), RoleReadOnly, x.org), JobFilter{OrganizationID: x.org, EndpointID: &endpoint, Type: "Restart", Active: true}, 1)
	if err != nil {
		s.noteError(err)
		// The engine cannot say, so a restart may be counting down: the safer reading.
		return true, nil
	}
	for _, j := range p.Items {
		if active(j.Status) {
			return true, nil
		}
	}
	return false, nil
}

type hyperVRow struct{ org, endpoint uuid.UUID }

// hyperVEndpoint finds the device's linked EasyPatch endpoint and the engine organization it belongs to.
func (s *Service) hyperVEndpoint(ctx context.Context, device uuid.UUID) (hyperVRow, bool, error) {
	var x hyperVRow
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT l.easypatch_id, e.endpoint_id FROM devices d
			JOIN easypatch_devices e ON e.device_id = d.id AND e.state = 'linked' AND e.endpoint_id IS NOT NULL
			JOIN easypatch_organizations l ON l.organization_id = d.organization_id WHERE d.id = $1`, device).Scan(&x.org, &x.endpoint)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return x, false, nil
	}
	return x, err == nil, err
}
