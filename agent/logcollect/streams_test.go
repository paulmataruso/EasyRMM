package logcollect

import (
	"context"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// Two streams (ADR-0060, Batches): once a server says it keeps them apart, the
// priority blocks go first and each stream is acknowledged by its own position.
func TestUploaderSendsPriorityFirstOnceTheServerKeepsTwoStreams(t *testing.T) {
	sp := newSpool(t)
	other, _ := logblock.Seal("custom.source", logblock.ClassOperational, events(2, "custom.source"))
	prio, _ := logblock.Seal("linux.auth", logblock.ClassSecurity, events(2, "linux.auth"))
	// Two other blocks, then two priority blocks: the priority ones have the higher numbers.
	for _, b := range []*logblock.Sealed{other, other, prio, prio} {
		_, _, _ = sp.Put(b)
	}
	type call struct {
		streams []string
		seqs    []int64
	}
	var calls []call
	u := &Uploader{Spool: sp, Send: func(_ context.Context, bt agentproto.CollectedBatch) (agentproto.CollectedAck, error) {
		var c call
		for _, x := range bt.Blocks {
			c.streams = append(c.streams, x.Stream)
			c.seqs = append(c.seqs, x.Seq)
		}
		calls = append(calls, c)
		ack := agentproto.CollectedAck{Streams: 2}
		if c.streams[0] == agentproto.StreamPriority {
			ack.PrioritySeq = c.seqs[len(c.seqs)-1]
		} else if c.streams[0] == "other" {
			ack.Seq = c.seqs[len(c.seqs)-1]
		} else {
			// The first request, before the server has said anything: one stream.
			ack.Seq, ack.PrioritySeq = c.seqs[len(c.seqs)-1], c.seqs[len(c.seqs)-1]
		}
		return ack, nil
	}}
	// Nothing is known of the server yet: the first request is the old one,
	// oldest first and untagged, and its answer teaches the agent.
	if _, err := u.Once(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(calls) != 1 || calls[0].streams[0] != "" || len(calls[0].seqs) != 4 {
		t.Fatalf("calls: %+v", calls)
	}
	// Now two streams: new blocks of both kinds go priority first.
	calls = nil
	o2, _, _ := sp.Put(other)
	p2, _, _ := sp.Put(prio)
	if _, err := u.Once(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(calls) != 2 || calls[0].streams[0] != agentproto.StreamPriority || calls[0].seqs[0] != p2 || calls[1].streams[0] != "other" || calls[1].seqs[0] != o2 {
		t.Fatalf("calls: %+v", calls)
	}
	if left, _ := sp.Size(); left != 0 {
		t.Fatal("blocks left")
	}
}

func TestSpoolAcksOneStreamApart(t *testing.T) {
	sp := newSpool(t)
	other, _ := logblock.Seal("custom.source", logblock.ClassOperational, events(1, "custom.source"))
	prio, _ := logblock.Seal("linux.auth", logblock.ClassSecurity, events(1, "linux.auth"))
	o, _, _ := sp.Put(other)
	p, _, _ := sp.Put(prio)
	if err := sp.AckStream(p, true); err != nil {
		t.Fatal(err)
	}
	left, _ := sp.Pending(10)
	if len(left) != 1 || left[0].Seq != o {
		t.Fatalf("the other stream's block must stay though a higher priority block was acknowledged: %+v", left)
	}
}
