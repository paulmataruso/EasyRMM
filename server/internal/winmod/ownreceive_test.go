package winmod

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/google/uuid"
)

func TestOwnReceive(t *testing.T) {
	recv := uuid.New()
	params := json.RawMessage(`{"pairOpId":"` + recv.String() + `","opId":"` + uuid.NewString() + `"}`)
	send := Action{Name: "hyperv.t_send", Pair: &PairSpec{Role: PairSend}}
	receive := Action{Name: "hyperv.t_receive", Pair: &PairSpec{Role: PairReceive}}
	for name, c := range map[string]struct {
		a      Action
		params json.RawMessage
		want   uuid.UUID
	}{
		"a send":                {send, params, recv},
		"a receive":             {receive, params, uuid.Nil},
		"no pair":               {Action{Name: "hyperv.t_op"}, params, uuid.Nil},
		"no pairOpId":           {send, json.RawMessage(`{"opId":"x"}`), uuid.Nil},
		"a pairOpId not a GUID": {send, json.RawMessage(`{"pairOpId":"nope"}`), uuid.Nil},
		"not JSON":              {send, json.RawMessage(`{`), uuid.Nil},
	} {
		if got := OwnReceive(c.a, c.params); got != c.want {
			t.Errorf("%s: %v, want %v", name, got, c.want)
		}
	}
	ctx := context.Background()
	if OwnReceiveOf(ctx) != uuid.Nil || WithOwnReceive(ctx, uuid.Nil) != ctx {
		t.Error("nothing named: ctx changed")
	}
	if got := OwnReceiveOf(WithOwnReceive(ctx, recv)); got != recv {
		t.Errorf("named: %v", got)
	}
}
