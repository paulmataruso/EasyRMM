package hyperv

import (
	"context"
	"encoding/json"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The watcher (plan section 1b.3). Every minute it reads op_status on each computer that has an open record, as the system
// caller, so that records are settled from the journal. It is not a Schedule, and it stops when nothing is open. It never
// sends anything that starts, cancels or changes Hyper-V work: a read, and the housekeeping close of a record the person
// already closed.

// Run ticks every WatchEvery until ctx ends. The first tick also looks for an updater rollback.
func (s *Service) Run(ctx context.Context) {
	tick := time.NewTicker(WatchEvery)
	defer tick.Stop()
	for {
		if err := s.Tick(ctx); err != nil && ctx.Err() == nil {
			s.log.Error("hyperv: watching the operations failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
	}
}

// Tick is one pass of the watcher.
func (s *Service) Tick(ctx context.Context) error {
	if err := s.settleUndelivered(ctx); err != nil {
		return err
	}
	if err := s.markUnread(ctx); err != nil {
		return err
	}
	if _, err := s.EvaluateHolds(ctx); err != nil {
		return err
	}
	if err := s.reconcileAfterRollback(ctx); err != nil {
		return err
	}
	if err := s.reassessAlerts(ctx); err != nil {
		return err
	}
	if err := s.judgeMoves(ctx); err != nil {
		return err
	}
	if err := s.judgeSplitBrains(ctx); err != nil {
		return err
	}
	if err := s.expireEnvelopes(ctx); err != nil {
		return err
	}
	if err := s.readWanted(ctx); err != nil {
		return err
	}
	return s.readHosts(ctx)
}

// wantRead asks the watcher to read these hosts' virtual machines, because a delete cannot be sure until they are.
func (s *Service) wantRead(hosts ...uuid.UUID) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.wanted == nil {
		s.wanted = map[uuid.UUID]bool{}
	}
	for _, h := range hosts {
		s.wanted[h] = true
	}
}

// readWanted starts the inventory of each host wantRead named, so that what waits for it goes on without a person. A
// host with a read under way, or started in the last pass, is left for a later one: that read may be from before what is
// waited for. What a restart of the server forgets, the next list of leftovers asks for again.
func (s *Service) readWanted(ctx context.Context) error {
	if s.start == nil {
		return nil
	}
	s.mu.Lock()
	hosts := make([]uuid.UUID, 0, len(s.wanted))
	for h := range s.wanted {
		hosts = append(hosts, h)
	}
	s.mu.Unlock()
	for _, h := range hosts {
		var busy bool
		if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM job_runs r JOIN jobs j ON j.id = r.job_id
				WHERE r.device_id = $1 AND j.kind = 'winmod' AND j.winmod->>'action' = $2 AND (r.created_at > now() - make_interval(secs => $3)
				  OR r.status IN ('queued', 'sent', 'running') AND r.created_at > now() - interval '10 minutes'))`,
				h, InventoryAction, WatchEvery.Seconds()).Scan(&busy)
		}); err != nil {
			return err
		}
		if busy {
			continue
		}
		s.mu.Lock()
		delete(s.wanted, h)
		s.mu.Unlock()
		if err := s.start(ctx, system(), h, InventoryAction, nil); err != nil {
			s.log.Debug("hyperv: the inventory a delete waits for was not asked for", "device", h, "error", err)
		}
	}
	return nil
}

// settleUndelivered moves a record on from what its run did: delivered runs become sent; a run that expired undelivered
// or was canceled before it was sent is not_started (the only ways a record is not_started without the host's word).
func (s *Service) settleUndelivered(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE hyperv_operations o SET state = 'sent' FROM job_runs r
			WHERE o.run_id = r.id AND o.state = 'recorded' AND r.sent_at IS NOT NULL`); err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT `+recordColumns+recordFrom+` JOIN job_runs r ON r.id = o.run_id
			WHERE o.state IN ('recorded', 'sent') AND r.sent_at IS NULL AND r.status IN ('expired', 'canceled') FOR UPDATE OF o`)
		if err != nil {
			return err
		}
		var recs []*Record
		for rows.Next() {
			r, err := scanRecord(rows)
			if err != nil {
				rows.Close()
				return err
			}
			recs = append(recs, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, r := range recs {
			if err := s.settle(ctx, tx, r, StateNotStarted, "system", map[string]any{"run": "never delivered"}); err != nil {
				return err
			}
		}
		return nil
	})
}

// markUnread makes unknown the open records of a computer the server has not read for six hours. They stay held.
func (s *Service) markUnread(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+recordColumns+recordFrom+` LEFT JOIN hyperv_host_reads h ON h.device_id = o.device_id
			WHERE o.state IN ('sent', 'running', 'interrupted') AND coalesce(h.read_at, o.created_at) < $1 FOR UPDATE OF o`, s.now().Add(-UnreadAfter))
		if err != nil {
			return err
		}
		var recs []*Record
		for rows.Next() {
			r, err := scanRecord(rows)
			if err != nil {
				rows.Close()
				return err
			}
			recs = append(recs, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, r := range recs {
			if err := s.toUnknown(ctx, tx, r, "The host has not been read for six hours."); err != nil {
				return err
			}
		}
		return nil
	})
}

// reconcileAfterRollback reads every Hyper-V host at once when an updater rollback happened since the last reconcile: a
// rollback restores the database as it was, so records and holds made since are gone, and the hosts' journals are the
// truth. The rollback's audit row is always newer than the restored reconcile time.
func (s *Service) reconcileAfterRollback(ctx context.Context) error {
	var devices []uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var reconciled time.Time
		if err := tx.QueryRow(ctx, `SELECT reconciled_at FROM hyperv_reconcile WHERE id FOR UPDATE`).Scan(&reconciled); err != nil {
			return err
		}
		var newest *time.Time
		if err := tx.QueryRow(ctx, `SELECT max(occurred_at) FROM audit_log WHERE action = 'updater.rolled_back'`).Scan(&newest); err != nil {
			return err
		}
		if newest == nil || !newest.After(reconciled) {
			return nil
		}
		rows, err := tx.Query(ctx, `SELECT d.id FROM devices d WHERE d.agent_public_key IS NOT NULL AND d.platform = 'windows'
			AND (EXISTS (SELECT 1 FROM hyperv_host_reads h WHERE h.device_id = d.id)
			  OR EXISTS (SELECT 1 FROM hyperv_operations o WHERE o.device_id = d.id)
			  OR EXISTS (SELECT 1 FROM windows_module_snapshots s WHERE s.device_id = d.id AND s.module = 'hyperv'))`)
		if err != nil {
			return err
		}
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return err
			}
			devices = append(devices, id)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `UPDATE hyperv_reconcile SET reconciled_at = now() WHERE id`)
		return err
	})
	if err != nil {
		return err
	}
	for _, d := range devices {
		s.startRead(ctx, d, nil)
	}
	return nil
}

// readHosts starts op_status on each computer with an open record that was not read in the last minute and has no read
// on its way, and sends the housekeeping close of records a person closed while their host was away.
func (s *Service) readHosts(ctx context.Context) error {
	type host struct {
		id     uuid.UUID
		reread []string
	}
	var hosts []host
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT o.device_id, coalesce(array_agg(o.id::text) FILTER (WHERE o.reread AND (o.settled_at IS NULL OR o.settled_at > $1::timestamptz - interval '1 day')), '{}')
			FROM hyperv_operations o
			LEFT JOIN hyperv_host_reads h ON h.device_id = o.device_id
			WHERE (o.settled_at IS NULL OR o.close_pending OR (o.reread AND o.settled_at > $1::timestamptz - interval '1 day'))
			  AND (h.read_at IS NULL OR h.read_at < $1::timestamptz OR EXISTS (SELECT 1 FROM hyperv_operations x WHERE x.device_id = o.device_id AND x.reread
				AND (x.settled_at IS NULL OR x.settled_at > $1::timestamptz - interval '1 day')))
			  AND NOT EXISTS (SELECT 1 FROM job_runs r JOIN jobs j ON j.id = r.job_id
				WHERE r.device_id = o.device_id AND j.kind = 'winmod' AND j.winmod->>'action' = $2 AND r.status IN ('queued', 'sent', 'running') AND r.created_at > $1::timestamptz - interval '10 minutes')
			GROUP BY o.device_id`, s.now().Add(-WatchEvery), StatusAction)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var h host
			if err := rows.Scan(&h.id, &h.reread); err != nil {
				return err
			}
			hosts = append(hosts, h)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	for _, h := range hosts {
		var params json.RawMessage
		if len(h.reread) > 0 {
			ids := h.reread
			if len(ids) > 50 {
				ids = ids[:50]
			}
			// The framework has no list parameter: the IDs go as one comma-separated text (a difference from the
			// contract's string[], noted in the branch notes).
			params = raw(map[string]any{"opIds": strings.Join(ids, ",")})
		}
		s.startRead(ctx, h.id, params)
	}
	return s.sendHousekeepingCloses(ctx)
}

// startRead starts op_status on the computer, as the system. A computer that cannot take it now (offline, the module off)
// is tried again at the next tick; the six-hour rule covers one that stays away.
func (s *Service) startRead(ctx context.Context, device uuid.UUID, params json.RawMessage) {
	if s.start == nil {
		return
	}
	err := s.start(ctx, system(), device, StatusAction, params)
	if e, ok := apperr.As(err); ok && e.Kind == apperr.KindInvalid && params != nil {
		// A host whose op_status does not take the IDs as text is still read, in full.
		err = s.start(ctx, system(), device, StatusAction, nil)
	}
	if err != nil {
		s.log.Debug("hyperv: the read of a host's operations was not started", "device", device, "error", err)
	}
}

type closeNote struct {
	id    uuid.UUID
	epoch int
}

// sendHousekeepingCloses tells a host that came back to close the entry of a record a person closed while it was away.
// It only marks the entry and deletes the hold; it starts no Hyper-V work (decided in review). It is sent when the host
// was read in the last five minutes, with the entry's own epoch.
func (s *Service) sendHousekeepingCloses(ctx context.Context) error {
	var notes []struct {
		device uuid.UUID
		closeNote
	}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT o.device_id, o.id, o.epoch FROM hyperv_operations o JOIN hyperv_host_reads h ON h.device_id = o.device_id
			WHERE o.close_pending AND h.read_at > $1::timestamptz
			  AND coalesce((o.detail->>'closeSentAt')::timestamptz, 'epoch') < $2::timestamptz`, s.now().Add(-5*time.Minute), s.now().Add(-10*time.Minute))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var n struct {
				device uuid.UUID
				closeNote
			}
			if err := rows.Scan(&n.device, &n.id, &n.epoch); err != nil {
				return err
			}
			notes = append(notes, n)
		}
		return rows.Err()
	})
	if err != nil || s.start == nil {
		return err
	}
	for _, n := range notes {
		p := raw(map[string]any{"opId": n.id.String(), "epoch": n.epoch, "housekeeping": true})
		if err := s.start(ctx, system(), n.device, CloseAction, p); err != nil {
			s.log.Debug("hyperv: the housekeeping close was not started", "operation", n.id, "error", err)
			continue
		}
		if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET detail = detail || jsonb_build_object('closeSentAt', $2::text) WHERE id = $1`, n.id, s.now().UTC().Format(time.RFC3339))
			return err
		}); err != nil {
			return err
		}
	}
	return nil
}
