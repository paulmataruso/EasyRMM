package jobs

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"fmt"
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

// levelServer is a fakeServer that also tells the protocol level of the
// server it plays, as the real client does.
type levelServer struct {
	*fakeServer
	level int
}

func (l levelServer) Level() int { return l.level }

func TestWorkerKeepsFullOutputOnlyForAServerThatReadsIt(t *testing.T) {
	for name, tc := range map[string]struct {
		level int
		full  bool
	}{
		"before the first heartbeat answer": {0, false},
		"a server of level 3":               {3, false},
		"a server of level 4":               {agentproto.ProtocolFullOutput, true},
	} {
		t.Run(name, func(t *testing.T) {
			pub, priv, _ := ed25519.GenerateKey(rand.Reader)
			h := newHarnessLate(t, t.TempDir(), pub, priv, func(ctx context.Context, _ agentproto.JobPayload, _ string) agentproto.ResultRequest {
				return agentproto.ResultRequest{Status: agentproto.RunSucceeded, Stdout: fmt.Sprint(fullOutputFrom(ctx))}
			})
			h.w.Client = levelServer{h.srv, tc.level}
			h.start()
			h.srv.polls <- &agentproto.PollResponse{Jobs: []agentproto.SignedJob{h.job(run1, "x")}}
			if _, res := h.srv.result(t); res.Stdout != fmt.Sprint(tc.full) {
				t.Errorf("full output %s, want %v", res.Stdout, tc.full)
			}
		})
	}
}
