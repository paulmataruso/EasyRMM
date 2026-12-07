package agentinstall

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
)

// Run follows the open installs until the context ends: the reaper, the timeouts, the guest's progress, the link's confirmation. Every
// step is idempotent and reads the database, so a restart of the server loses nothing: the rows and the tokens are in PostgreSQL.
func (s *Service) Run(ctx context.Context) {
	t := time.NewTicker(PollEvery)
	defer t.Stop()
	purged := time.Time{}
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		s.Tick(ctx)
		if now := s.now(); now.Sub(purged) >= time.Hour {
			purged = now
			if err := s.purge(ctx); err != nil {
				s.log.Error("agentinstall: purging ended installs", "err", err)
			}
		}
	}
}

// openRow is what a tick needs of an open install.
type openRow struct {
	id, host, org uuid.UUID
	state, vmID   string
	created       time.Time
	updated       time.Time
	progressKnown bool
	device        *uuid.UUID
	enrolledAt    *time.Time
}

// Tick makes one pass: it ends what has run out of time, asks the host for the progress of what is installing, and settles what has enrolled.
func (s *Service) Tick(ctx context.Context) {
	rows, err := s.openRows(ctx)
	if err != nil {
		s.log.Error("agentinstall: reading the open installs", "err", err)
		return
	}
	now := s.now()
	live := map[uuid.UUID]bool{}
	for _, r := range rows {
		live[r.id] = true
		switch r.state {
		case hvaccess.InstallStatePending, hvaccess.InstallStatePreflight:
			// The server died after the token was minted and before the job was started: revoke it.
			if now.Sub(r.created) >= PendingReap {
				s.endWith(ctx, r.id, hvaccess.InstallStateFailed, "setup_timeout", false)
			}
		case hvaccess.InstallStateStarting:
			if now.Sub(r.updated) >= StartingLimit {
				// The start's result never came: the host may have written something in the guest, so a clean-up is offered.
				s.endWith(ctx, r.id, hvaccess.InstallStateFailed, "setup_timeout", true)
			}
		case hvaccess.InstallStateInstalling:
			limit := UnknownProgressLimit
			if r.progressKnown {
				limit = InstallingLimit
			}
			if now.Sub(r.created) >= limit {
				s.endWith(ctx, r.id, hvaccess.InstallStateFailed, "enrollment_failed", true)
				continue
			}
			s.askProgress(ctx, r)
		case hvaccess.InstallStateEnrolled:
			s.settle(ctx, r)
		}
	}
	s.mu.Lock()
	for id := range s.asked {
		if !live[id] {
			delete(s.asked, id)
		}
	}
	s.mu.Unlock()
}

func (s *Service) openRows(ctx context.Context) ([]openRow, error) {
	var out []openRow
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, host_device_id, organization_id, state, vm_id, created_at, updated_at, device_id,
				coalesce((detail->>'progressKnown')::boolean, false), (detail->>'enrolledAt')
			FROM hyperv_agent_installs WHERE state IN ('pending', 'preflight', 'starting', 'installing', 'enrolled', 'enrolled_waiting_approval') ORDER BY created_at`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var r openRow
			var at *string
			if err := rows.Scan(&r.id, &r.host, &r.org, &r.state, &r.vmID, &r.created, &r.updated, &r.device, &r.progressKnown, &at); err != nil {
				return err
			}
			if at != nil {
				if t, err := time.Parse(time.RFC3339, *at); err == nil {
					r.enrolledAt = &t
				}
			}
			out = append(out, r)
		}
		return rows.Err()
	})
	return out, err
}

// endWith ends an install in a transaction of its own; one that ended meanwhile is left as it is.
func (s *Service) endWith(ctx context.Context, id uuid.UUID, state, code string, cleanup bool) {
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, err := s.loadForUpdate(ctx, tx, id)
		if err != nil || x == nil {
			return err
		}
		return s.end(ctx, tx, audit.SystemActor("agentinstall"), x, state, code, cleanup)
	})
	if err != nil {
		s.log.Error("agentinstall: ending an install", "install", id, "err", err)
	}
}

// askProgress has the host read the guest's key-value item, which needs no guest credential. At most one read per install is asked for every
// poll; a host that is away answers nothing, and the install waits for the enrollment alone.
func (s *Service) askProgress(ctx context.Context, r openRow) {
	s.mu.Lock()
	last := s.asked[r.id]
	if s.now().Sub(last) < PollEvery-time.Second {
		s.mu.Unlock()
		return
	}
	s.asked[r.id] = s.now()
	s.mu.Unlock()
	params, _ := json.Marshal(map[string]string{"vmId": r.vmID, "installId": r.id.String()})
	if _, err := s.jobs.Run(ctx, access.System("agentinstall"), r.host, actionStatus, params, ""); err != nil {
		s.log.Debug("agentinstall: asking for the progress", "install", r.id, "err", err)
	}
}

// evidenceOf says what the computer shares with the VM: its serial number and its MACs against the VM's, and whether the computer has
// reported its hardware at all.
type evidenceOf struct {
	reported bool
	shared   []string
	vmKnown  bool
	online   bool
}

func (s *Service) evidence(ctx context.Context, r openRow) (evidenceOf, error) {
	var ev evidenceOf
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var vmSerial string
		var vmMACs []string
		if err := tx.QueryRow(ctx, `SELECT bios_serial, macs FROM hyperv_guests WHERE host_device_id = $1 AND vm_id = $2`, r.host, r.vmID).Scan(&vmSerial, &vmMACs); err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		var serial string
		var macs []string
		var seen *time.Time
		err := tx.QueryRow(ctx, `SELECT upper(coalesce(di.data->'system'->>'serial', '')),
				coalesce((SELECT array_agg(upper(regexp_replace(i->>'mac', '[^0-9A-Fa-f]', '', 'g')))
					FROM jsonb_array_elements(CASE WHEN jsonb_typeof(di.data->'interfaces') = 'array' THEN di.data->'interfaces' ELSE '[]'::jsonb END) i
					WHERE jsonb_typeof(i) = 'object'), '{}'), d.agent_last_seen_at
			FROM devices d LEFT JOIN device_inventory di ON di.device_id = d.id WHERE d.id = $1`, r.device).Scan(&serial, &macs, &seen)
		if err != nil {
			return err
		}
		ev.online = seen != nil && s.now().Sub(*seen) <= OnlineWithin
		ev.reported = serial != "" || len(macs) > 0
		vm := hyperv.GuestVM{Serial: hyperv.NormalizeSerial(vmSerial), MACs: vmMACs}
		ev.vmKnown = vm.Serial != "" || len(vm.MACs) > 0
		ev.shared = vm.Evidence(hyperv.Match{Device: *r.device, Serial: serial, MACs: macs})
		return nil
	})
	return ev, err
}

// settle follows a computer that enrolled: the link is confirmed when its serial number or a MAC matches the VM's, shown as a proposal
// when its hardware report contradicts the VM, and the install is done when the computer's agent is online and the link has been judged
// (or the window for it has passed). Nothing is ever revoked here.
func (s *Service) settle(ctx context.Context, r openRow) {
	if r.device == nil {
		return
	}
	ev, err := s.evidence(ctx, r)
	if err != nil {
		s.log.Error("agentinstall: reading the enrolled computer", "install", r.id, "err", err)
		return
	}
	waited := r.enrolledAt == nil || s.now().Sub(*r.enrolledAt) >= ConfirmWindow
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, err := s.loadForUpdate(ctx, tx, r.id)
		if err != nil || x == nil || x.State != hvaccess.InstallStateEnrolled {
			return err
		}
		switch {
		case len(ev.shared) > 0:
			if _, err := tx.Exec(ctx, `UPDATE hyperv_agent_installs SET link_evidence = 'install_token_confirmed', updated_at = now() WHERE id = $1`, x.ID); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `UPDATE hyperv_guests SET link_basis = 'install_token_confirmed' WHERE host_device_id = $1 AND vm_id = $2 AND guest_device_id = $3 AND link_state = 'linked'`, x.HostID, x.VMID, *r.device); err != nil {
				return err
			}
			x.LinkEvidence = hvaccess.LinkEvidenceInstallTokenConfirmed
		case ev.reported && ev.vmKnown:
			// Its own report contradicts the VM: shown as a proposal for a person to accept, nothing revoked.
			if _, err := tx.Exec(ctx, `UPDATE hyperv_guests SET guest_device_id = NULL, link_state = 'proposed', link_basis = '', candidates = ARRAY[$3]::uuid[], evidence = '{}'::jsonb
				WHERE host_device_id = $1 AND vm_id = $2 AND guest_device_id = $3 AND link_state = 'linked'`, x.HostID, x.VMID, *r.device); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `UPDATE hyperv_agent_installs SET state = 'enrolled_unverified', failure_code = 'enrolled_unverified', link_evidence = NULL, updated_at = now() WHERE id = $1`, x.ID); err != nil {
				return err
			}
			x.State, x.FailureCode = hvaccess.InstallStateEnrolledUnverified, "enrolled_unverified"
			return s.auditInstall(ctx, tx, audit.SystemActor("agentinstall"), hvaccess.AuditAgentInstallEnrolled, x, map[string]any{"verified": false})
		case !waited:
			// Nothing matches or contradicts yet (its hardware is not reported, or the VM's serial number and MACs are not known): the window is open.
			return nil
		}
		if !ev.online {
			return nil
		}
		return s.end(ctx, tx, audit.SystemActor("agentinstall"), x, hvaccess.InstallStateDone, "", false)
	})
	if err != nil {
		s.log.Error("agentinstall: settling an install", "install", r.id, "err", err)
	}
}

// purge removes the installs that ended long ago.
func (s *Service) purge(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM hyperv_agent_installs WHERE ended_at IS NOT NULL AND ended_at < $1`, s.now().Add(-PurgeAfter))
		return err
	})
}
