package runner

import (
	"context"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

type fakeTamper struct {
	got []*agentproto.TamperProtection
}

func (f *fakeTamper) Answered(_ context.Context, p *agentproto.TamperProtection) {
	f.got = append(f.got, p)
}

func TestTamperGuardIsToldEveryAnswerIncludingOnesWithoutThePolicy(t *testing.T) {
	(&Runner{}).tamperAnswered(context.Background(), &agentproto.TamperProtection{Enabled: true}) // none wired: nothing happens
	f := &fakeTamper{}
	r := &Runner{Tamper: f}
	r.tamperAnswered(context.Background(), &agentproto.TamperProtection{Enabled: true})
	r.tamperAnswered(context.Background(), nil)
	if len(f.got) != 2 || f.got[0] == nil || f.got[1] != nil {
		t.Errorf("answers seen = %+v", f.got)
	}
}
