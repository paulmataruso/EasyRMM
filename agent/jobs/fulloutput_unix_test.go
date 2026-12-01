//go:build unix

// The worker's harness runs sh scripts.

package jobs

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"fmt"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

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
