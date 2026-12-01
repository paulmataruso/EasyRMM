package jobs

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestFullCaptureKeepsThreeMiBAndMarksWhatItDropped(t *testing.T) {
	c := newFullCapture()
	line := []byte(strings.Repeat("y", 1023) + "\n")
	for range 2048 { // 2 MiB: all of it fits
		_, _ = c.Write(line)
	}
	if s, cut := c.Text(); cut || len(s) != 2048*1024 {
		t.Fatalf("2 MiB: len %d cut %v", len(s), cut)
	}
	for range 6144 { // 8 MiB in all
		_, _ = c.Write(line)
	}
	s, cut := c.Text()
	if !cut || len(s) > agentproto.MaxStreamBytes || len(s) < 3<<20 || !strings.Contains(s, "bytes omitted") {
		t.Errorf("8 MiB: len %d cut %v", len(s), cut)
	}
	// An agent that talks to an older server keeps what that server keeps.
	l := newCapture()
	_, _ = l.Write([]byte(strings.Repeat("y", 1<<20)))
	if s, _ := l.Text(); len(s) > agentproto.MaxLegacyStreamBytes {
		t.Errorf("legacy: len %d", len(s))
	}
}

func TestFitStreamsCutsWhatJSONEscapingWouldMakeTooLong(t *testing.T) {
	// Control characters escape to six bytes each.
	res := agentproto.ResultRequest{Stdout: strings.Repeat("\x01", 3<<20), Stderr: "e"}
	fitStreams(&res)
	if requestSize(res) > agentproto.MaxResultBody || !res.StdoutTruncated || res.StderrTruncated || !strings.Contains(res.Stdout, "bytes omitted") {
		t.Errorf("size %d, cut %v", requestSize(res), res.StdoutTruncated)
	}
	small := agentproto.ResultRequest{Stdout: "ok"}
	fitStreams(&small)
	if small.Stdout != "ok" || small.StdoutTruncated {
		t.Error("a request that fits was changed")
	}
	// Streams too short to cut further are left as they are.
	tiny := agentproto.ResultRequest{Error: strings.Repeat("\x01", 3<<20)}
	fitStreams(&tiny)
}
