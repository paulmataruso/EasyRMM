package relay

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// watchEvery is how often an open browser session is checked against the rules that can end it (a variable so a test can
// shorten it).
var watchEvery = newTunable(5 * time.Second)

// nativeWatchEvery is how often an open native session is checked (the contract's reaper interval): a feature switched off ends
// its sessions within that time. A variable so a test can shorten it.
var nativeWatchEvery = newTunable(hvaccess.NativeLimitReaperSeconds * time.Second)

// reapEvery is how often the reaper runs.
var reapEvery = 10 * time.Second

// watch ends a session when a rule says so: idle too long (a browser session), past its longest time, its web session revoked
// or its user disabled, its rights removed, its VM or computer gone or changed. It runs for the life of the session.
func (s *Service) watch(l *live) {
	every := watchEvery.Get()
	if l.front.Kind() == hvaccess.FrontNative {
		every = nativeWatchEvery.Get()
	}
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-l.ctx.Done():
			return
		case <-t.C:
		case <-l.poke:
		}
		if reason := s.verdict(l); reason != "" {
			s.end(l, reason)
			return
		}
	}
}

// verdict is the reason to end a session now, or "". The rules of ADR-0107's lifecycle table apply per front and per kind:
//   - idle input counts for a browser session only (the Remote Desktop app enforces its own idle limit);
//   - the console sign-in is checked for revocation and its absolute expiry, never its 2-hour idle expiry;
//   - rights are read again every NativeLimitRightsRecheckSeconds, for both fronts;
//   - a native session ends when the feature is switched off;
//   - the target is checked by kind: a VM in the host's inventory and running, or a device in the organization with the relay
//     capability.
func (s *Service) verdict(l *live) string {
	ctx, cancel := context.WithTimeout(l.ctx, 10*time.Second)
	defer cancel()
	t := s.timings(ctx)
	now := s.now()
	switch {
	case l.front.Kind() == hvaccess.FrontBrowser && now.Sub(time.Unix(0, l.activity.Load())) >= t.idle:
		return hvaccess.CloseIdle
	case now.Sub(time.Unix(0, l.created.Load())) >= t.max:
		return hvaccess.CloseHardTimeout
	}
	if r := s.signInVerdict(ctx, l, now); r != "" {
		return r
	}
	if l.front.Kind() == hvaccess.FrontNative {
		if on, err := s.nativeEnabled(ctx, l.sess.OrganizationID); err == nil && !on {
			return hvaccess.CloseFeatureOff
		}
	}
	if now.Sub(time.Unix(0, l.lastRights.Load())) >= hvaccess.NativeLimitRightsRecheckSeconds*time.Second {
		if r := s.rightsVerdict(ctx, l); r != "" {
			return r
		}
		l.lastRights.Store(now.UnixNano())
	}
	return s.targetVerdict(ctx, l)
}

// signInVerdict ends a session whose person is no longer active or whose web session was revoked or passed its absolute expiry.
func (s *Service) signInVerdict(ctx context.Context, l *live, now time.Time) string {
	var status string
	var revoked bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT u.status, (s.revoked_at IS NOT NULL OR s.expires_at <= $3) FROM users u
			LEFT JOIN sessions s ON s.id = $2 AND s.user_id = u.id WHERE u.id = $1`, l.sess.OperatorID, l.webSession, now).Scan(&status, &revoked)
	})
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return hvaccess.CloseUserDisabled
	case err != nil:
		return "" // a read that failed ends nothing; the next one decides
	case status != "active":
		return hvaccess.CloseUserDisabled
	case revoked:
		return hvaccess.CloseSessionRevoked
	}
	return ""
}

// targetVerdict checks what the session reaches, by kind. A console or guest session needs its VM in the host's latest
// inventory and running. A device session needs its device in the organization it was opened in and still listing the relay
// capability (an agent that lost it cannot serve the session); without this split a device session would end as a moved VM at
// the first check.
func (s *Service) targetVerdict(ctx context.Context, l *live) string {
	if l.sess.Kind == hvaccess.KindDeviceRDP {
		d, err := s.currentDevice(ctx, l.sess.DeviceID)
		switch {
		case errors.Is(err, pgx.ErrNoRows):
			return hvaccess.CloseDeviceMoved
		case err != nil:
			return ""
		case d.org != l.sess.OrganizationID:
			return hvaccess.CloseDeviceMoved
		case !d.rdpCapable:
			return hvaccess.CloseAgentLost
		}
		return ""
	}
	v, err := s.inventoryVM(ctx, l.sess.DeviceID, l.sess.VMID)
	switch {
	case apperrNotFound(err):
		return hvaccess.CloseVMMoved
	case err != nil:
		return ""
	}
	if _, ok := stateRefusal(v.state); !ok {
		return hvaccess.CloseVMStopped
	}
	return ""
}

// device is the current standing of a computer a session reaches: where it is now, and whether its agent lists the device
// relay capability.
type device struct {
	org, site  uuid.UUID
	rdpCapable bool
}

func (s *Service) currentDevice(ctx context.Context, id uuid.UUID) (device, error) {
	var d device
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id,
			coalesce(CASE WHEN agent_accepts_build IS NOT DISTINCT FROM coalesce(agent_sha256, agent_version) THEN agent_accepts END, '{}'::text[]) @> ARRAY[$2]::text[]
			FROM devices WHERE id = $1`, id, hvaccess.CapabilityRDPRelay).Scan(&d.org, &d.site, &d.rdpCapable)
	})
	return d, err
}

// rightsVerdict builds the operator's rights again, as at redemption, and ends the session with rights_removed when they no
// longer cover it: remote desktop at the computer's site (the console right for a console, the Hyper-V view right for a VM
// session), and, for a VM linked to a computer, remote desktop on that computer too. A person whose rights cannot be read keeps
// the session until the next check.
//
// There is no hook that announces a role or membership change, so this check, every five minutes, is the only one.
func (s *Service) rightsVerdict(ctx context.Context, l *live) string {
	c, err := s.cfg.Caller(ctx, l.sess.OperatorID)
	if err != nil {
		return ""
	}
	d, err := s.currentDevice(ctx, l.sess.DeviceID)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return hvaccess.CloseDeviceMoved
	case err != nil:
		return ""
	case d.org != l.sess.OrganizationID:
		return hvaccess.CloseDeviceMoved
	}
	site := rbac.Site(d.org, d.site)
	if !c.Can(rbac.PermRemoteDesktop, site) || !devscope.Allowed(d.org) {
		return hvaccess.CloseRightsRemoved
	}
	if l.sess.Kind == hvaccess.KindDeviceRDP {
		return ""
	}
	if !c.Can(rbac.PermHyperVView, site) || (l.sess.Kind == hvaccess.KindConsole && !c.Can(rbac.PermHyperVConsole, site)) {
		return hvaccess.CloseRightsRemoved
	}
	gid, linked, err := s.guests.LinkedGuest(ctx, l.sess.DeviceID, l.sess.VMID)
	if err != nil {
		return ""
	}
	if linked {
		g, err := s.currentDevice(ctx, gid)
		if err != nil {
			return hvaccess.CloseRightsRemoved
		}
		if !c.Can(rbac.PermRemoteDesktop, rbac.Site(g.org, g.site)) || !devscope.Allowed(g.org) {
			return hvaccess.CloseRightsRemoved
		}
	}
	return ""
}

// Run is the reaper: on start it closes every session the last run left open, then every few seconds it closes a pending
// session past its time (45 seconds for a browser session, the token's expiry plus 30 seconds for a native one), an open row
// with no session behind it, and once a day purges old rows.
func (s *Service) Run(ctx context.Context) {
	if _, err := s.reapOrphans(ctx, true); err != nil && ctx.Err() == nil {
		s.log.Error("hyperv relay: closing the sessions of the last run failed", "error", err)
	}
	t := time.NewTicker(reapEvery)
	defer t.Stop()
	purged := time.Time{}
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		if _, err := s.reapOrphans(ctx, false); err != nil && ctx.Err() == nil {
			s.log.Error("hyperv relay: the reaper failed", "error", err)
		}
		if s.now().Sub(purged) > 24*time.Hour {
			if _, err := s.PurgeClosed(ctx); err == nil {
				purged = s.now()
			}
		}
	}
}

// reapOrphans closes rows that have no session in memory: at start, every open or pending row (server_restarted); later,
// a pending row past its time and an open row whose agent has not answered for a minute and a half (agent_lost). Sessions held
// in memory are not touched here: they end by their own rules, except a pending one that never got its stream, which is ended
// through its own end so its ends are closed too.
//
// A pending browser row is reaped 45 seconds after it was made. A pending native row is made at the download, not at the
// connection, so it has its token's life to be used: it is reaped at the token's expiry plus 30 seconds as not_connected. Once
// the token was redeemed the row waits for the agent, and the 45 seconds count from then.
func (s *Service) reapOrphans(ctx context.Context, start bool) (int, error) {
	type row struct {
		id     uuid.UUID
		reason string
	}
	var rows []row
	now := s.now()
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		q := `SELECT id, CASE WHEN $1 THEN 'server_restarted'
				WHEN state = 'pending' AND front = 'native' AND gateway_redeemed_at IS NULL THEN 'not_connected'
				WHEN state = 'pending' THEN 'setup_timeout' ELSE 'agent_lost' END
			FROM hyperv_relay_sessions WHERE state <> 'closed' AND ($1 OR (state = 'pending' AND (
				(front = 'browser' AND created_at < $2)
				OR (front = 'native' AND gateway_redeemed_at IS NULL AND gateway_expires_at < $3)
				OR (front = 'native' AND gateway_redeemed_at IS NOT NULL AND coalesce(agent_issued_at, gateway_redeemed_at) < $2)))
			OR (state = 'open' AND coalesce(last_ping_at, opened_at) < $4))`
		rs, err := tx.Query(ctx, q, start, now.Add(-hvaccess.LimitPendingReapSeconds*time.Second),
			now.Add(-hvaccess.NativeLimitPendingReapGraceSeconds*time.Second), now.Add(-9*hvaccess.LimitPingSeconds*time.Second))
		if err != nil {
			return err
		}
		defer rs.Close()
		for rs.Next() {
			var r row
			if err := rs.Scan(&r.id, &r.reason); err != nil {
				return err
			}
			rows = append(rows, r)
		}
		return rs.Err()
	})
	if err != nil {
		return 0, err
	}
	for _, r := range rows {
		s.endByID(ctx, r.id, r.reason)
	}
	return len(rows), nil
}

// RelayOpenResult is the host's answer to relay_open (or the device's rdp_relay_open) when the job finished without the agent
// having dialed in: a refusal code (target_not_vm_address, no_host_path, vm_not_running, shielded_vm, agent_too_old, rdp_off
// and so on) ends the session at once with that code, so the viewer shows why. A success changes nothing: the agent's stream is
// the proof.
func (s *Service) RelayOpenResult(ctx context.Context, session uuid.UUID, ok bool, code string) {
	if ok || code == "" {
		return
	}
	if _, known := hvaccess.Refusals[code]; !known && code != "shielded_vm" && code != "vm_busy" {
		code = hvaccess.CloseAgentStreamClosed
	}
	s.endByID(ctx, session, code)
}
