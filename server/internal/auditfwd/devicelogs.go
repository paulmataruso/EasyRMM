package auditfwd

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// Device log forwarding (ADR-0060, "Forwarding"). A forwarder per destination
// walks the store's blocks in the order they were stored, up to an exact
// horizon (the oldest transaction still running), so that no block can appear
// later behind a position. The position is kept in the main database, beside
// the destination, with the identity of the store it was made against; a
// store that was reset, restored or moved gets the position reset to its
// horizon, and the gap is shown and audited. Delivery is at least once and in
// order.

const (
	posBlock   = "block"
	posHorizon = "horizon"
	// DefaultLogFacility is local0.
	DefaultLogFacility = 16
	// logBlocksPerRound is how many blocks one round reads for a destination.
	logBlocksPerRound = 20
	// writeEvents is how many events one write to a destination holds at most.
	writeEvents = 1000
	// maxLogEvent bounds a message, under the 64 KiB frame.
	maxLogEvent = 32 << 10
	// FailingAfter is how long delivery may fail before the console is told.
	FailingAfter = 15 * time.Minute
	// lockLogs is the advisory lock class of a destination's device logs.
	lockLogs = 6107215593022
)

// LogSource is the log store as the forwarder reads it.
type LogSource interface {
	Ready() bool
	Identity(ctx context.Context) (string, error)
	Horizon(ctx context.Context) (horizon, xmax int64, err error)
	BlocksAfter(ctx context.Context, txid, id, horizon int64, f logstore.ForwardFilter, limit int) ([]logstore.ForwardBlock, error)
	Oldest(ctx context.Context) (txid, id int64, start time.Time, ok bool, err error)
	EventsBetween(ctx context.Context, from, to time.Time, orgs []uuid.UUID) (int64, error)
}

// SetLogs has the service forward device logs from the store.
func (s *Service) SetLogs(l LogSource) { s.logs = l }

// ForwardLogs sends the next blocks of device logs to each destination that
// carries them, and returns how many events it sent.
func (s *Service) ForwardLogs(ctx context.Context) (int, error) {
	if s.logs == nil || !s.logs.Ready() {
		return 0, nil
	}
	var ids []uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id FROM syslog_destinations WHERE carries_logs AND enabled ORDER BY created_at, id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			ids = append(ids, id)
		}
		return rows.Err()
	})
	if err != nil {
		return 0, err
	}
	total := 0
	var failed error
	for _, id := range ids {
		n, ferr := s.forwardLogsTo(ctx, id)
		total += n
		if ferr != nil && failed == nil {
			failed = ferr
		}
	}
	return total, failed
}

// names are what the message names a device by.
type names struct{ org, site, device, host string }

func (s *Service) lookupNames(ctx context.Context, tx pgx.Tx, devices []uuid.UUID) (map[uuid.UUID]names, error) {
	out := map[uuid.UUID]names{}
	if len(devices) == 0 {
		return out, nil
	}
	rows, err := tx.Query(ctx, `SELECT d.id, o.name, st.name, d.name, d.hostname FROM devices d
		JOIN organizations o ON o.id = d.organization_id JOIN sites st ON st.id = d.site_id WHERE d.id = ANY($1)`, devices)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var n names
		if err := rows.Scan(&id, &n.org, &n.site, &n.device, &n.host); err != nil {
			return nil, err
		}
		out[id] = n
	}
	return out, rows.Err()
}

func (s *Service) forwardLogsTo(ctx context.Context, id uuid.UUID) (int, error) {
	sent := 0
	var failed error
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var locked bool
		if err := tx.QueryRow(ctx, `SELECT pg_try_advisory_xact_lock($1, hashtext($2))`, int32(lockLogs%1_000_000_007), id.String()).Scan(&locked); err != nil {
			return err
		}
		if !locked {
			return nil
		}
		r, err := loadRow(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if r == nil || !r.carriesLogs || !r.enabled {
			s.dropConn(id)
			return nil
		}
		ident, err := s.logs.Identity(ctx)
		if err != nil {
			return nil //nolint:nilerr // the store is unavailable: nothing to do, nothing wrong with the destination
		}
		horizon, xmax, err := s.logs.Horizon(ctx)
		if err != nil {
			return nil //nolint:nilerr // the store is unavailable: nothing to do, nothing wrong with the destination
		}
		// Where to start: a destination without a position starts at the
		// horizon and says from when; another store, or one that went back,
		// resets the position to the horizon, and the gap is shown and audited.
		reset := ""
		switch {
		case r.posKind == "":
			reset = "start"
		case r.logsStore != ident:
			reset = "store"
		case r.posKind == posBlock && r.posXID > xmax:
			reset = "store_back"
		}
		if reset != "" {
			return s.resetLogsPosition(ctx, tx, r, ident, horizon, reset)
		}
		if gap, err := s.checkGap(ctx, tx, r); err != nil {
			return err
		} else if gap {
			r, err = loadRow(ctx, tx, id, false)
			if err != nil || r == nil {
				return err
			}
		}
		blocks, err := s.logs.BlocksAfter(ctx, r.posXID, r.posID, horizon, logstore.ForwardFilter{Organizations: r.logOrgs, Sources: r.logSources}, logBlocksPerRound)
		if err != nil {
			return nil //nolint:nilerr // the store is unavailable: nothing to do, nothing wrong with the destination
		}
		if len(blocks) == 0 {
			if horizon > r.posXID {
				_, err = tx.Exec(ctx, `UPDATE syslog_destinations SET logs_pos_kind = $2, logs_pos_xid = $3, logs_pos_id = 0 WHERE id = $1`, id, posHorizon, horizon)
			}
			return err
		}
		devs := make([]uuid.UUID, 0, len(blocks))
		for _, b := range blocks {
			if !slices.Contains(devs, b.DeviceID) {
				devs = append(devs, b.DeviceID)
			}
		}
		nm, err := s.lookupNames(ctx, tx, devs)
		if err != nil {
			return err
		}
		d, err := s.destinationOf(r)
		var cn *conn
		if err == nil {
			cn, err = s.connect(ctx, id, d, r.updatedAt.String())
		}
		if err != nil {
			failed = err
			return s.recordFailure(ctx, tx, r, d, err, "logs")
		}
		var msgs [][]byte
		flush := func() error {
			if len(msgs) == 0 {
				return nil
			}
			e := cn.send(msgs)
			msgs = msgs[:0]
			return e
		}
		for _, b := range blocks {
			evs, oerr := logblock.Open(b.Codec, b.Data)
			if oerr != nil {
				s.log.Warn("device log forwarding: a stored block could not be opened; it is passed over", "block", b.ID, "error", oerr)
			}
			n := nm[b.DeviceID]
			f := newFormatter(r.logFacility, headerField(firstNonEmpty(n.host, n.device), 255), s.version)
			for _, ev := range evs {
				m := logMessage(f, b, n, ev, r.logSensitive)
				msgs = append(msgs, m)
				sent++
				if len(msgs) >= writeEvents {
					if err = flush(); err != nil {
						break
					}
				}
			}
			if err == nil {
				err = flush()
			}
			if err != nil {
				s.dropConn(id)
				failed = err
				return s.recordFailure(ctx, tx, r, d, err, "logs")
			}
			// The position moves at block ends, in the same transaction: at
			// least once, never out of order.
			if _, err = tx.Exec(ctx, `UPDATE syslog_destinations SET logs_pos_kind = $2, logs_pos_xid = $3, logs_pos_id = $4, logs_last_sent_at = now()
				WHERE id = $1`, id, posBlock, b.TxID, b.ID); err != nil {
				return err
			}
		}
		if sent > 0 {
			if err := recordDelivery(ctx, tx, r.id, "logs", true, sent, ""); err != nil {
				return err
			}
		}
		return s.recordSuccess(ctx, tx, r, d)
	})
	if err != nil {
		return 0, err
	}
	return sent, failed
}

func firstNonEmpty(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

// resetLogsPosition moves a destination's position to the store's horizon.
// A destination with none yet just starts there; one made against another
// store, or ahead of this one, has a gap, which is shown and audited
// (logs.position_reset) with the events the store's facts count over the time
// it covers, as far as they are known.
func (s *Service) resetLogsPosition(ctx context.Context, tx pgx.Tx, r *row, ident string, horizon int64, why string) error {
	var gap int64
	var from *time.Time
	if why != "start" && r.logsLastSentAt != nil {
		from = r.logsLastSentAt
		gap, _ = s.logs.EventsBetween(ctx, *from, s.now(), r.logOrgs)
	}
	if _, err := tx.Exec(ctx, `UPDATE syslog_destinations SET logs_pos_kind = $2, logs_pos_xid = $3, logs_pos_id = 0, logs_store = $4,
			logs_since = now(), logs_gap_events = logs_gap_events + $5,
			logs_gap_at = CASE WHEN $6 THEN now() ELSE logs_gap_at END WHERE id = $1`,
		r.id, posHorizon, horizon, ident, gap, why != "start"); err != nil {
		return err
	}
	if why == "start" {
		return nil
	}
	det := map[string]any{"destination": r.name, "reason": why, "eventsMissed": gap}
	if from != nil {
		det["from"] = from.UTC().Format(time.RFC3339)
	}
	return s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("forwarding"), Action: "logs.position_reset",
		TargetType: "syslog_destination", TargetID: r.id.String(), OrganizationID: derefID(r.org), Outcome: audit.Success, Details: det})
}

func derefID(p *uuid.UUID) uuid.UUID {
	if p == nil {
		return uuid.Nil
	}
	return *p
}

// checkGap sees whether the store dropped blocks a destination had not
// received (it was down past retention): its position is behind the oldest
// block the store holds and that block started well after the last one sent.
// The position jumps to the oldest, and the events missed are counted from the
// facts, shown, and audited (logs.gap).
func (s *Service) checkGap(ctx context.Context, tx pgx.Tx, r *row) (bool, error) {
	if r.posKind != posBlock || r.logsLastSentAt == nil {
		return false, nil
	}
	otx, oid, start, ok, err := s.logs.Oldest(ctx)
	if err != nil || !ok || otx == 0 {
		return false, nil //nolint:nilerr // no oldest block: no gap to report
	}
	if (otx <= r.posXID && (otx != r.posXID || oid <= r.posID)) || !start.After(r.logsLastSentAt.Add(2*time.Hour)) {
		return false, nil
	}
	missed, _ := s.logs.EventsBetween(ctx, *r.logsLastSentAt, start, r.logOrgs)
	if _, err := tx.Exec(ctx, `UPDATE syslog_destinations SET logs_pos_kind = $2, logs_pos_xid = $3, logs_pos_id = $4,
			logs_gap_events = logs_gap_events + $5, logs_gap_at = now() WHERE id = $1`, r.id, posBlock, otx, oid-1, missed); err != nil {
		return false, err
	}
	return true, s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("forwarding"), Action: "logs.gap",
		TargetType: "syslog_destination", TargetID: r.id.String(), OrganizationID: derefID(r.org), Outcome: audit.Success,
		Details: map[string]any{"destination": r.name, "eventsMissed": missed, "from": r.logsLastSentAt.UTC().Format(time.RFC3339), "to": start.UTC().Format(time.RFC3339)}})
}

// logMessage is one event as RFC 5424: HOSTNAME the device's host name, APP-NAME
// easyrmm, MSGID the source, and MSG the event as JSON with its organization,
// site and device (IDs and names), source, code, level, times and fields.
// Sensitive fields go only where the destination says so; a message over
// 32 KiB is cut to fit.
func logMessage(f formatter, b logstore.ForwardBlock, n names, ev logblock.Event, sensitive bool) []byte {
	body := map[string]any{
		"organization": map[string]any{"id": b.OrganizationID, "name": n.org},
		"site":         map[string]any{"id": b.SiteID, "name": n.site},
		"device":       map[string]any{"id": b.DeviceID, "name": n.device},
		"source":       ev.Source, "code": ev.ID, "level": ev.Level, "time": ev.Time.UTC().Format(time.RFC3339Nano),
		"message": ev.Message, "fields": ev.Fields,
	}
	if sensitive && len(ev.Sensitive) > 0 {
		body["sensitive"] = ev.Sensitive
	}
	raw, _ := json.Marshal(body)
	if len(raw) > maxLogEvent {
		body["message"] = cutString(ev.Message, 4096)
		delete(body, "fields")
		delete(body, "sensitive")
		body["truncated"] = true
		raw, _ = json.Marshal(body)
	}
	return f.format(ev.Time, logSeverity(ev.Level), ev.Source, raw)
}

func cutString(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return strings.ToValidUTF8(s[:n], "")
}

func logSeverity(level string) int {
	switch level {
	case "error":
		return 3
	case "warn":
		return 4
	case "debug":
		return 7
	}
	return 6
}

// recordFailure notes a failed delivery on the destination, and after fifteen
// minutes of failing raises the console alert and the audit event
// logs.forwarding_failing.
func (s *Service) recordFailure(ctx context.Context, tx pgx.Tx, r *row, d Destination, cause error, kind string) error {
	msg := describe(d, cause)
	if err := recordDelivery(ctx, tx, r.id, kind, false, 0, msg); err != nil {
		return err
	}
	s.mu.Lock()
	same := s.failing[r.id] == msg
	s.failing[r.id] = msg
	s.mu.Unlock()
	if !same {
		s.log.Warn("forwarding: cannot deliver to the destination", "error", msg, "destination", r.name, "collector", d.Address(), "transport", d.Transport)
	}
	if _, err := tx.Exec(ctx, `UPDATE syslog_destinations SET last_error = $2, last_error_at = now(),
			failing_since = coalesce(failing_since, $3) WHERE id = $1`, r.id, msg, s.now()); err != nil {
		return err
	}
	since := s.now()
	if r.failingSince != nil {
		since = *r.failingSince
	}
	if !r.failingAlerted && s.now().Sub(since) >= FailingAfter {
		if _, err := tx.Exec(ctx, `UPDATE syslog_destinations SET failing_alerted = true WHERE id = $1`, r.id); err != nil {
			return err
		}
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("forwarding"), Action: "logs.forwarding_failing",
			TargetType: "syslog_destination", TargetID: r.id.String(), OrganizationID: derefID(r.org), Outcome: audit.Failure,
			Details: map[string]any{"destination": r.name, "error": msg, "since": since.UTC().Format(time.RFC3339)}}); err != nil {
			return err
		}
		if s.notices != nil {
			_ = s.notices.Raise(context.WithoutCancel(ctx), r.org, "syslog_destination_failing", r.id.String(),
				"A syslog destination is not receiving: "+r.name, fmt.Sprintf("Delivery to %s has failed for %d minutes: %s", d.Address(), int(s.now().Sub(since).Minutes()), msg))
		}
	}
	return nil
}

// recordSuccess clears a destination's failing state, and tells the console it
// recovered if it had raised the alert.
func (s *Service) recordSuccess(ctx context.Context, tx pgx.Tx, r *row, d Destination) error {
	s.mu.Lock()
	was := s.failing[r.id]
	delete(s.failing, r.id)
	s.mu.Unlock()
	if was != "" {
		s.log.Info("forwarding: delivering again", "destination", r.name, "collector", d.Address())
	}
	if r.failingSince == nil && !r.failingAlerted {
		return nil
	}
	if _, err := tx.Exec(ctx, `UPDATE syslog_destinations SET failing_since = NULL, failing_alerted = false WHERE id = $1`, r.id); err != nil {
		return err
	}
	if !r.failingAlerted {
		return nil
	}
	if s.notices != nil {
		_ = s.notices.Resolve(context.WithoutCancel(ctx), r.org, "syslog_destination_failing", r.id.String())
	}
	return s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("forwarding"), Action: "logs.forwarding_recovered",
		TargetType: "syslog_destination", TargetID: r.id.String(), OrganizationID: derefID(r.org), Outcome: audit.Success,
		Details: map[string]any{"destination": r.name}})
}

// clearFailing resolves the alert of a destination that was deleted.
func (s *Service) clearFailing(ctx context.Context, id uuid.UUID, o Owner) {
	s.mu.Lock()
	delete(s.failing, id)
	s.mu.Unlock()
	if s.notices != nil {
		var org *uuid.UUID
		if !o.Platform() {
			org = &o.Organization
		}
		_ = s.notices.Resolve(context.WithoutCancel(ctx), org, "syslog_destination_failing", id.String())
	}
}
