package relay

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// SQLGuests reads the host's guest links (WP-G's hyperv_guests: host_device_id, vm_id, guest_device_id, link_state). Only
// a link a person accepted counts: a proposal names a guess, and a guess must not decide who may reach a VM.
type SQLGuests struct{ DB *database.DB }

// LinkedGuest is Guests.
func (g SQLGuests) LinkedGuest(ctx context.Context, host uuid.UUID, vmID string) (uuid.UUID, bool, error) {
	var guest uuid.UUID
	err := g.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT guest_device_id FROM hyperv_guests WHERE host_device_id = $1 AND lower(vm_id) = $2
			AND link_state = 'linked' AND guest_device_id IS NOT NULL`, host, vmID).Scan(&guest)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, false, nil
	}
	if err != nil {
		return uuid.Nil, false, err
	}
	return guest, true, nil
}
