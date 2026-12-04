package fix

import (
	"context"
	"encoding/json"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/bitlocker"
)

// The BitLocker control's fix is handed to the BitLocker module's enable action (ADR-0078, amended 2026-12-04; ADR-0081).
// The fix queue holds the agreement, the typed name, the step-up and the audit; the action does the rest in this order:
// the server's escrow gate (a key the server can store and verify), the agent's own check of the computer (a TPM that is
// ready), the recovery password escrowed to the server and verified, and only then encryption. Nothing here encrypts.

// bitlockerVolume is the volume the control is about: the system volume.
const bitlockerVolume = "C:"

// preflight refuses, before anything is recorded, a fix that cannot work on a computer: BitLocker where the computer has
// not reported a TPM, or reports none. The agent checks the TPM again before it changes anything.
func (s *Service) preflight(ctx context.Context, items []loaded) error {
	for _, it := range items {
		if it.winmodAction() == "" {
			continue
		}
		if len(items) != 1 {
			return apperr.Invalid("itemIds", "BitLocker is turned on for one computer at a time.")
		}
		var raw []byte
		err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			err := tx.QueryRow(ctx, `SELECT data->'security'->'tpm' FROM device_inventory WHERE device_id = $1`, it.DeviceID).Scan(&raw)
			if err == pgx.ErrNoRows {
				return nil
			}
			return err
		})
		if err != nil {
			return err
		}
		var t *agentproto.TPMFacts
		if len(raw) == 0 || json.Unmarshal(raw, &t) != nil || t == nil {
			return apperr.Conflict("no_tpm", "This computer has not reported a TPM, so BitLocker is not turned on. Nothing was changed.")
		}
		if !t.Present {
			return apperr.Conflict("no_tpm", "This computer has no TPM, so BitLocker is not turned on. Nothing was changed.")
		}
	}
	return nil
}

// createBitLockerJob runs the enable action for an item's computer. The module's own gate refuses it first when the
// recovery key cannot be escrowed and verified, and the agent escrows and verifies the key again before it encrypts.
func (s *Service) createBitLockerJob(ctx context.Context, c access.Caller, it loaded, action string) (uuid.UUID, error) {
	params, err := json.Marshal(map[string]string{"computer": it.DeviceName, "volume": bitlockerVolume, "encryption": bitlocker.UsedSpace})
	if err != nil {
		return uuid.Nil, err
	}
	run, err := s.jobs.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: it.DeviceID, Action: action, Params: params, Confirm: action + ":" + it.DeviceName})
	if err != nil {
		return uuid.Nil, err
	}
	return run.JobID, nil
}
