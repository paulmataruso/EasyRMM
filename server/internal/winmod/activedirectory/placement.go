package activedirectory

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// CheckPlacement is ADR-0075 section 3's rule that a write goes to the chosen
// controller of its domain and nowhere else. The jobs service asks it, while it
// creates a winmod job, for every change of this module:
// a change sent to a controller that is not the one the server chose for that
// controller's domain is refused with 409 not_chosen_controller, and no job
// exists. A read is served by any controller, so it is not checked. A
// controller whose domain has not been read yet, or a domain where no
// controller qualifies, is not refused: the script addresses the computer it
// runs on, and the next read decides.
func (s *Service) CheckPlacement(ctx context.Context, org, device uuid.UUID, a winmod.Action) error {
	// Resuming SYSVOL replication repairs the controller it runs on and writes
	// nothing to the directory, so it runs on whichever controller is paused.
	if a.Module != modules.ActiveDirectory || !a.Changes || a.Name == actionSysvolResume {
		return nil
	}
	// The server's own read of the directory: the domains table and the
	// snapshots are not the caller's to see, so this is not the caller's transaction.
	var d *Domain
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var raw []byte
		if err := tx.QueryRow(ctx, `SELECT st.data FROM windows_module_snapshots st
			WHERE st.device_id = $1 AND st.action = 'active_directory.status' AND st.params_hash = ''`, device).Scan(&raw); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return nil // not read yet: it has no domain to belong to
			}
			return err
		}
		var st Status
		if err := json.Unmarshal(raw, &st); err != nil || st.DomainSID == "" {
			return nil //nolint:nilerr // a status that does not parse names no domain: the server cannot tell, so it does not refuse
		}
		var err error
		d, err = s.domainOf(ctx, tx, org, st.DomainSID)
		return err
	})
	if err != nil {
		return fmt.Errorf("activedirectory: choosing the controller: %w", err)
	}
	if d == nil || d.Chosen == nil || *d.Chosen == device {
		return nil
	}
	name := ""
	for _, c := range d.Controllers {
		if c.DeviceID == *d.Chosen {
			name = c.Name
		}
	}
	return apperr.Conflict("not_chosen_controller",
		"Changes to the domain "+d.Name+" go to "+name+", the controller chosen for it. Open this view on that computer, or pin this one on the domain card first.")
}
