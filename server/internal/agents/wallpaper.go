package agents

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The session wallpaper (ADR-0111): while a technician has a remote desktop
// session open on a device, the heartbeat answer carries a WallpaperPolicy
// and the agent shows the device's details on the console user's desktop.
// The remote gateway counts the sessions; an organization can switch the
// feature off.

// SetDesktopSessions gives the service the count of a device's open remote
// desktop sessions, by MeshCentral node ID.
func (s *Service) SetDesktopSessions(f func(node string) int) { s.desktops = f }

// SetRDPSessions gives the service the count of a device's open Remote
// Desktop app sessions (ADR-0107) and the operator of one.
func (s *Service) SetRDPSessions(f func(device uuid.UUID) (int, uuid.UUID)) { s.rdp = f }

// RDPChanged is called when a device's count of Remote Desktop app sessions
// changed: its agent is asked to check in at once.
func (s *Service) RDPChanged(device uuid.UUID) {
	if s.wake != nil {
		s.wake(device, "desktop")
	}
}

// DesktopChanged is called when a device's count of desktop sessions changed:
// its agent is asked to check in at once, so the picture comes and goes
// without waiting for the next heartbeat.
func (s *Service) DesktopChanged(ctx context.Context, node string) {
	if s.wake == nil || node == "" {
		return
	}
	var id uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id FROM devices WHERE mesh_node_id = $1`, node).Scan(&id)
	})
	if err != nil {
		return // not a device of ours, or none yet
	}
	s.wake(id, "desktop")
}

// wallpaperPolicy is the policy for a device's heartbeat answer: nil while no
// desktop session is open, while the organization switched the feature off,
// and when the details cannot be read (the agent then waits its quiet time
// before putting the wallpaper back, so one failed read changes nothing).
func (s *Service) wallpaperPolicy(ctx context.Context, d *Device) *agentproto.WallpaperPolicy {
	n := 0
	if s.desktops != nil && d.MeshNodeID != "" {
		n = s.desktops(d.MeshNodeID)
	}
	r, op := 0, uuid.Nil
	if s.rdp != nil {
		r, op = s.rdp(d.ID)
	}
	if n <= 0 && r <= 0 {
		return nil
	}
	p := &agentproto.WallpaperPolicy{Sessions: n, RDPSessions: r}
	var on bool
	var rdpTech string
	var design *uuid.UUID
	var hash *string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT o.session_wallpaper, o.name, st.name,
				coalesce((SELECT u.display_name FROM remote_grants g JOIN users u ON u.id = g.user_id
					WHERE g.device_id = dv.id AND g.kind = 'desktop' AND g.redeemed_at > now() - interval '1 day'
					ORDER BY g.redeemed_at DESC LIMIT 1), '')
				, coalesce((SELECT display_name FROM users WHERE id = $2), ''),
				coalesce(i.data->'system'->>'serial', ''), coalesce(i.data->'system'->>'model', ''), wd.id, wd.hash
			FROM devices dv JOIN organizations o ON o.id = dv.organization_id JOIN sites st ON st.id = dv.site_id
			LEFT JOIN device_inventory i ON i.device_id = dv.id
			LEFT JOIN wallpaper_assignments wa ON wa.organization_id = o.id
			LEFT JOIN wallpaper_settings ws ON true
			LEFT JOIN wallpaper_designs wd ON wd.id = CASE WHEN wa.organization_id IS NULL THEN ws.default_design_id ELSE wa.design_id END
			WHERE dv.id = $1`, d.ID, op).Scan(&on, &p.Organization, &p.Site, &p.Technician, &rdpTech, &p.Serial, &p.Model, &design, &hash)
	})
	if err != nil {
		s.log.Warn("agents: reading the session wallpaper's details failed", "error", err, "device_id", d.ID)
		return nil
	}
	if !on {
		return nil
	}
	if p.Technician == "" || n <= 0 {
		p.Technician = rdpTech
	}
	if design != nil && hash != nil {
		p.Design = &agentproto.WallpaperDesignRef{ID: design.String(), Hash: *hash}
	}
	return p
}

// wakeTimeout bounds DesktopChanged's database read when the gateway calls it.
const wakeTimeout = 5 * time.Second

// DesktopChangedAsync is DesktopChanged for the gateway: it does not make the
// caller wait.
func (s *Service) DesktopChangedAsync(node string) {
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), wakeTimeout)
		defer cancel()
		s.DesktopChanged(ctx, node)
	}()
}
