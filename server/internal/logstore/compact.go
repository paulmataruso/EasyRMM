package logstore

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Compaction (ADR-0060 amendment). An agent uploads every ten seconds, so a
// block of one source holds about twenty events; a month of a thousand
// devices is some thirty million rows, and every text search opens them. The
// hourly job merges the small blocks of one device, source and hour into
// blocks of at least CompactTarget events (the last of an hour may be
// smaller), each with its bloom filter, in one transaction that deletes what
// it merged. Nothing a reader sees changes: the same events, the same facts.
const (
	// CompactTarget is how many events a merged block holds at least, and
	// the size under which a block is small enough to be merged.
	CompactTarget = 400
	// CompactBudget is the longest one run works. What it does not reach, the
	// next run does.
	CompactBudget = 10 * time.Minute
	// compactAge is how old a block's end is before it is merged: the hour is
	// over, the syslog forwarder has long taken it, and a late block of the
	// hour (an agent catching up) has had its chance to arrive first.
	compactAge = 2 * time.Hour
	// compactGroups is how many groups one look for work finds.
	compactGroups = 200
)

type compactGroup struct {
	device uuid.UUID
	source string
	class  string
	hour   time.Time
}

// Compact merges small blocks, for at most budget, and returns how many it
// replaced by merged ones. It never runs two merges of one device at once and
// is safe to run on every instance: a block another run merged first makes a
// merge fail and be tried again later.
func (s *Store) Compact(ctx context.Context, budget time.Duration) (int, error) {
	if !s.Ready() {
		return 0, ErrUnavailable
	}
	deadline := s.now().Add(budget)
	cutoff := s.now().Add(-compactAge)
	failed := map[compactGroup]bool{}
	replaced := 0
	for ctx.Err() == nil && s.now().Before(deadline) {
		groups, err := s.compactCandidates(ctx, cutoff)
		if err != nil {
			return replaced, err
		}
		progress := false
		for _, g := range groups {
			if failed[g] {
				continue
			}
			if ctx.Err() != nil || !s.now().Before(deadline) {
				break
			}
			n, err := s.compactGroup(ctx, g, cutoff)
			if err != nil {
				failed[g] = true
				s.log.Warn("log store: a group of small blocks could not be merged", "device_id", g.device, "source", g.source, "error", err)
				continue
			}
			if n > 0 {
				progress = true
				replaced += n
			} else {
				failed[g] = true
			}
		}
		if !progress {
			break
		}
	}
	if replaced > 0 {
		s.log.Info("log store: merged small blocks", "blocks", replaced)
	}
	return replaced, ctx.Err()
}

// compactCandidates finds groups of a device's small blocks of one source in
// one hour, of which there are two or more.
func (s *Store) compactCandidates(ctx context.Context, cutoff time.Time) ([]compactGroup, error) {
	var out []compactGroup
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT device_id, source, retention_class, date_trunc('hour', start_time)
			FROM log_blocks WHERE end_time < $1 AND event_count < $2 AND retention_class <> 'forward'
			GROUP BY 1, 2, 3, 4 HAVING count(*) > 1 ORDER BY min(end_time) LIMIT `+fmt.Sprint(compactGroups), cutoff, CompactTarget)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var g compactGroup
			if err := rows.Scan(&g.device, &g.source, &g.class, &g.hour); err != nil {
				return err
			}
			out = append(out, g)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, fmt.Errorf("logstore: looking for small blocks: %w", s.unavailable(ctx, err))
	}
	return out, nil
}

type smallBlock struct {
	id         int64
	seq        int64
	codec      string
	data       []byte
	org, site  uuid.UUID
	received   time.Time
	start, end time.Time
	count      int
}

// compactGroup merges one group in one transaction and returns how many
// blocks it replaced.
func (s *Store) compactGroup(ctx context.Context, g compactGroup, cutoff time.Time) (int, error) {
	replaced := 0
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		replaced = 0
		rows, err := tx.Query(ctx, `SELECT id, seq, codec, compressed_data, organization_id, site_id, received_at, start_time, end_time, event_count
			FROM log_blocks WHERE device_id = $1 AND source = $2 AND retention_class = $3
			  AND start_time >= $4 AND start_time < $4 + interval '1 hour' AND end_time < $5 AND event_count < $6
			ORDER BY start_time, id`, g.device, g.source, g.class, g.hour, cutoff, CompactTarget)
		if err != nil {
			return err
		}
		var blocks []smallBlock
		for rows.Next() {
			var b smallBlock
			if err := rows.Scan(&b.id, &b.seq, &b.codec, &b.data, &b.org, &b.site, &b.received, &b.start, &b.end, &b.count); err != nil {
				rows.Close()
				return err
			}
			blocks = append(blocks, b)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, chunk := range chunks(blocks) {
			if len(chunk) < 2 {
				continue
			}
			if err := s.mergeChunk(ctx, tx, g, chunk); err != nil {
				return err
			}
			replaced += len(chunk)
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	return replaced, nil
}

// chunks cuts a group's blocks, oldest first, into runs of at least
// CompactTarget events (the last may be shorter), never mixing the
// organizations or sites of a device that was moved.
func chunks(blocks []smallBlock) [][]smallBlock {
	var out [][]smallBlock
	var cur []smallBlock
	events := 0
	for _, b := range blocks {
		if len(cur) > 0 && (cur[0].org != b.org || cur[0].site != b.site) {
			out, cur, events = append(out, cur), nil, 0
		}
		cur = append(cur, b)
		events += b.count
		if events >= CompactTarget {
			out, cur, events = append(out, cur), nil, 0
		}
	}
	if len(cur) > 0 {
		out = append(out, cur)
	}
	return out
}

// mergeChunk replaces the blocks by one: it inserts the merge (with the
// highest of their sequence numbers, which is what the stream's position and
// a repeated block's check look at), then deletes the blocks, and fails, so
// that the transaction rolls back, unless it deleted exactly them.
func (s *Store) mergeChunk(ctx context.Context, tx pgx.Tx, g compactGroup, chunk []smallBlock) error {
	var evs []logblock.Event
	ids := make([]int64, 0, len(chunk))
	last := chunk[0]
	for _, b := range chunk {
		got, err := logblock.Open(b.codec, b.data)
		if err != nil {
			return fmt.Errorf("opening block %d: %w", b.id, err)
		}
		evs = append(evs, got...)
		ids = append(ids, b.id)
		if b.seq > last.seq {
			last.seq = b.seq
		}
		if b.received.After(last.received) {
			last.received = b.received
		}
	}
	if len(evs) == 0 {
		return errors.New("the blocks hold no events")
	}
	sealed, err := logblock.Seal(g.source, logblock.ClassFor(g.source), evs)
	if err != nil {
		return err
	}
	fj, err := factsJSON(sealed.Facts)
	if err != nil {
		return err
	}
	// The old blocks go first: the merge takes the sequence number of one of
	// them, which the table's uniqueness would otherwise refuse. tx_id 0 keeps
	// the syslog forwarder from sending the merged events a second time.
	var n int64
	if err := tx.QueryRow(ctx, `SELECT easyrmm_logs_delete_blocks($1, $2)`, g.device, ids).Scan(&n); err != nil {
		return err
	}
	if n != int64(len(ids)) {
		return fmt.Errorf("another run merged these blocks first (%d of %d were left)", n, len(ids))
	}
	if _, err := tx.Exec(ctx, `INSERT INTO log_blocks (device_id, organization_id, site_id, seq, source, retention_class,
			start_time, end_time, event_count, raw_bytes, codec, compressed_data, facts, bloom, received_at, tx_id)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, 0)`,
		g.device, chunk[0].org, chunk[0].site, last.seq, sealed.Source, g.class,
		sealed.Start, sealed.End, sealed.Count, sealed.Raw, sealed.Codec, sealed.Data, fj, logblock.BuildBloom(evs), last.received); err != nil {
		return err
	}
	return nil
}
