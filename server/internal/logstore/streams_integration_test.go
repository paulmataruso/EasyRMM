//go:build integration

package logstore_test

import (
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// Two streams (ADR-0060, Batches): the priority stream is acknowledged apart
// from the other, so a priority block of a higher number never passes the
// other blocks below it.
func TestIngestKeepsTwoStreamsApart(t *testing.T) {
	f := newFx(t)
	other1 := sealed(t, "linux.journal", ev(0, "one"))
	other2 := sealed(t, "linux.journal", ev(time.Minute, "two"))
	prio := sealed(t, "linux.auth", logblock.Event{Time: t0, Level: "warn", ID: "sshd", Message: "Failed password"})
	prio.Stream = agentproto.StreamPriority
	other1.Stream, other2.Stream = "other", "other"
	other1.Seq, other2.Seq, prio.Seq = 1, 2, 3

	// The priority block goes first though its number is the highest.
	ack := f.ingest(f.device1(), agentproto.CollectedBatch{Blocks: []agentproto.CollectedBlock{prio}})
	if ack.PrioritySeq != 3 || ack.Seq != 0 || ack.Streams != 2 {
		t.Fatalf("ack %+v", ack)
	}
	// The blocks below it are still taken: they are the other stream's.
	ack = f.ingest(f.device1(), agentproto.CollectedBatch{Blocks: []agentproto.CollectedBlock{other1, other2}})
	if ack.Seq != 2 || ack.PrioritySeq != 3 {
		t.Fatalf("ack %+v", ack)
	}
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE device_id = $1`, f.dev); n != 3 {
		t.Fatalf("%d blocks, want 3", n)
	}
	// A repeat of either is skipped.
	f.ingest(f.device1(), agentproto.CollectedBatch{Blocks: []agentproto.CollectedBlock{prio}})
	f.ingest(f.device1(), agentproto.CollectedBatch{Blocks: []agentproto.CollectedBlock{other1}})
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE device_id = $1`, f.dev); n != 3 {
		t.Fatalf("%d blocks after repeats, want 3", n)
	}
}

// An agent that sends no stream gets the old behaviour, and the position of
// both streams moves with it, so that it can start to send two.
func TestIngestOneStreamMovesBothPositions(t *testing.T) {
	f := newFx(t)
	ack := f.ingest(f.device1(), batch(5, sealed(t, "linux.journal", ev(0, "one")), sealed(t, "linux.journal", ev(time.Minute, "two"))))
	if ack.Seq != 6 || ack.PrioritySeq != 6 || ack.Streams != 2 {
		t.Fatalf("ack %+v", ack)
	}
	prio := sealed(t, "linux.auth", logblock.Event{Time: t0, Level: "warn", ID: "sshd", Message: "x"})
	prio.Stream, prio.Seq = agentproto.StreamPriority, 5
	ack = f.ingest(f.device1(), agentproto.CollectedBatch{Blocks: []agentproto.CollectedBlock{prio}})
	if ack.PrioritySeq != 6 {
		t.Fatalf("a priority block at or below the old position was taken: %+v", ack)
	}
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE device_id = $1`, f.dev); n != 2 {
		t.Fatalf("%d blocks, want 2", n)
	}
}
