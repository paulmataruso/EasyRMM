package relay

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// factsMaxAge is how old the host's console_info may be and still decide a guest address. The console's dialog reads it when
// it opens, so a session that follows is a few seconds behind it.
const factsMaxAge = 10 * time.Minute

// hostFacts is the part of the host's console_info a guest address is checked against: the host's own addresses (the LAN
// one, and the internal and NAT switch ones) and the addresses the host proved for the VM (the neighbor table and the VM's
// own adapters, never what the guest says).
type hostFacts struct {
	Addresses      []string `json:"addresses"`
	GuestAddresses []string `json:"guestAddresses"`
}

// guestTargetRefusal is the refusal code for a guest address that is not the VM's: the host's own address (its LAN address or
// the internal switch's), or one the host did not find for this VM. "" means the address may go on to the agent, which proves
// it again from Hyper-V's own configuration.
func guestTargetRefusal(f hostFacts, addr netip.Addr) string {
	addr = addr.Unmap()
	has := func(list []string) bool {
		for _, s := range list {
			if a, err := netip.ParseAddr(s); err == nil && a.Unmap() == addr {
				return true
			}
		}
		return false
	}
	switch {
	case has(f.GuestAddresses):
		return ""
	case has(f.Addresses):
		return "target_not_vm_address"
	case len(f.GuestAddresses) == 0:
		return "address_unknown"
	}
	return "target_not_vm_address"
}

// consoleInfoKey is the key of the VM's console_info in the host's module snapshots (the same one the console's read of it
// is stored under).
func consoleInfoKey(vmID string) (string, error) {
	raw, err := json.Marshal(map[string]string{"vmId": vmID})
	if err != nil {
		return "", err
	}
	return winmod.ParamsKey(raw)
}

// checkGuestTarget refuses a guest address that the host's latest console_info says is not the VM's. It needs that read: the
// console's dialog makes it before it offers an address. With none (or an old one), the agent's proof, which every session
// passes whatever the server said, is what decides.
func (s *Service) checkGuestTarget(ctx context.Context, host uuid.UUID, vmID string, addr netip.Addr) error {
	key, err := consoleInfoKey(vmID)
	if err != nil {
		return nil //nolint:nilerr // a key that cannot be made means no facts; the agent decides
	}
	var raw []byte
	var taken time.Time
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT data, taken_at FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.console_info' AND params_hash = $2`,
			host, key).Scan(&raw, &taken)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	var f hostFacts
	if s.now().Sub(taken) > factsMaxAge {
		return nil // too old to decide on: the agent's own proof decides
	}
	if json.Unmarshal(raw, &f) != nil {
		return nil //nolint:nilerr // a report this server cannot read decides nothing: the agent's own proof decides
	}
	if code := guestTargetRefusal(f, addr); code != "" {
		return Refusal(code)
	}
	return nil
}
