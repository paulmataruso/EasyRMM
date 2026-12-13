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
	// GuestOS is what Hyper-V's Key-Value Pair Exchange says the guest runs: windows, linux or unknown.
	GuestOS        string   `json:"guestOs"`
	Addresses      []string `json:"addresses"`
	GuestAddresses []string `json:"guestAddresses"`
	EnhancedMode   bool     `json:"enhancedMode"`
}

// guestTargetRefusal is the refusal code for a guest address that is not the VM's: the host's own address (its LAN address or
// the internal switch's), or one the host did not find for this VM. "" means the address may go on to the agent, which proves
// it again from Hyper-V's own configuration.
func guestTargetRefusal(f hostFacts, addr netip.Addr) string {
	// Remote Desktop is for Windows (ADR-0108): a VM that Hyper-V itself reports as Linux is refused, linked or not.
	if f.GuestOS == "linux" {
		return "guest_not_windows"
	}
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
// console's dialog makes it before it offers an address, and console_info is stored (it has a Freshness) so that this finds it.
// With none, an old one, or one it cannot read, it refuses with console_info_needed rather than let the address through: the
// dialog reads it again and retries once. The agent's own proof still runs on every session; this is the server's own check.
func (s *Service) checkGuestTarget(ctx context.Context, host uuid.UUID, vmID string, addr netip.Addr) error {
	return CheckGuestTarget(ctx, s.db, s.now, host, vmID, addr)
}

// CheckGuestTarget is checkGuestTarget with its inputs named, so that a test can run it on what the module's real run stored.
func CheckGuestTarget(ctx context.Context, db *database.DB, now func() time.Time, host uuid.UUID, vmID string, addr netip.Addr) error {
	key, err := consoleInfoKey(vmID)
	if err != nil {
		return Refusal("console_info_needed")
	}
	var raw []byte
	var taken time.Time
	err = db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT data, taken_at FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.console_info' AND params_hash = $2`,
			host, key).Scan(&raw, &taken)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return Refusal("console_info_needed")
	}
	if err != nil {
		return err
	}
	var f hostFacts
	if now().Sub(taken) > factsMaxAge || json.Unmarshal(raw, &f) != nil {
		return Refusal("console_info_needed")
	}
	if code := guestTargetRefusal(f, addr); code != "" {
		return Refusal(code)
	}
	return nil
}

// enhancedFactsMaxAge is how old the host's console_info may be and still switch a console to the enhanced session. The viewer
// reads it just before it opens (30 seconds at most), so a read older than this is not the one that was meant.
const enhancedFactsMaxAge = 2 * time.Minute

// hostEnhanced says whether the host's latest console_info reports its enhanced session mode on. With no read, an old one or one
// that cannot be read the answer is no, and the console is the basic session.
func (s *Service) hostEnhanced(ctx context.Context, host uuid.UUID, vmID string) bool {
	key, err := consoleInfoKey(vmID)
	if err != nil {
		return false
	}
	var raw []byte
	var taken time.Time
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT data, taken_at FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.console_info' AND params_hash = $2`,
			host, key).Scan(&raw, &taken)
	})
	var f hostFacts
	return err == nil && s.now().Sub(taken) <= enhancedFactsMaxAge && json.Unmarshal(raw, &f) == nil && f.EnhancedMode
}
