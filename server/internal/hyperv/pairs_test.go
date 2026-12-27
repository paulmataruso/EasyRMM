package hyperv

import (
	"encoding/json"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The verdict on a move (ADR-0115 section 1.2): moved only on both journals' success, not moved only on a fresh read of A that lists the
// VM after a send that did not succeed, pending while a fact is missing, unresolved otherwise; critical only when fresh reads show the VM
// running on neither host.
func TestJudgeMove(t *testing.T) {
	onA := hostSight{Fresh: true, Whole: true, Listed: true, Running: true}
	offA := hostSight{Fresh: true, Whole: true, Listed: true}
	gone := hostSight{Fresh: true, Whole: true}
	cut := hostSight{Fresh: true}
	old := hostSight{}
	for _, c := range []struct {
		name string
		f    moveFacts
		want verdict
	}{
		{"send open", moveFacts{SendOpen: true, SendState: StateRunning, RecvOpen: true, RecvState: StateRunning}, verdict{Verdict: VerdictPending}},
		{"both succeeded", moveFacts{SendState: StateSucceeded, RecvState: StateSucceeded}, verdict{Verdict: VerdictMoved}},
		{"send succeeded, receive waits", moveFacts{SendState: StateSucceeded, RecvOpen: true, RecvState: StateRunning}, verdict{Verdict: VerdictPending}},
		{"send succeeded, receive failed, no reads", moveFacts{SendState: StateSucceeded, RecvState: StateFailed}, verdict{Verdict: VerdictUnresolved, ReadA: true, ReadB: true}},
		{"send succeeded, receive failed, running nowhere", moveFacts{SendState: StateSucceeded, RecvState: StateFailed, A: gone, B: gone}, verdict{Verdict: VerdictUnresolved, Critical: true}},
		{"send succeeded, receive abandoned, off on A", moveFacts{SendState: StateSucceeded, RecvState: StateAbandoned, A: offA, B: gone}, verdict{Verdict: VerdictUnresolved, Critical: true}},
		{"send succeeded, no receive record, running on A", moveFacts{SendState: StateSucceeded, A: onA, B: gone}, verdict{Verdict: VerdictUnresolved}},
		{"send failed, no fresh read of A", moveFacts{SendState: StateFailed, RecvOpen: true, RecvState: StateRunning, A: old}, verdict{Verdict: VerdictPending, ReadA: true}},
		{"send failed, A lists it", moveFacts{SendState: StateFailed, RecvOpen: true, RecvState: StateRunning, A: onA}, verdict{Verdict: VerdictNotMoved}},
		{"send canceled, A lists it off", moveFacts{SendState: StateCanceled, RecvOpen: true, RecvState: StateRunning, A: offA}, verdict{Verdict: VerdictNotMoved}},
		{"send rolled back, A lists it", moveFacts{SendState: StateRolledBack, RecvState: StateFailed, A: onA}, verdict{Verdict: VerdictNotMoved}},
		{"send not started, A lists it", moveFacts{SendState: StateNotStarted, RecvOpen: true, RecvState: StateRunning, A: onA}, verdict{Verdict: VerdictNotMoved}},
		{"send abandoned, A does not list it", moveFacts{SendState: StateAbandoned, RecvOpen: true, RecvState: StateRunning, A: gone}, verdict{Verdict: VerdictUnresolved, ReadB: true}},
		{"send failed, A's list cut", moveFacts{SendState: StateFailed, RecvOpen: true, RecvState: StateRunning, A: cut, B: gone}, verdict{Verdict: VerdictUnresolved}},
		{"send failed, receive saw the VM arrive", moveFacts{SendState: StateFailed, RecvState: StateSucceeded, A: onA, B: onA}, verdict{Verdict: VerdictUnresolved}},
		{"role: send open", moveFacts{Cluster: true, SendOpen: true, SendState: StateRunning, RecvOpen: true, RecvState: StateRunning}, verdict{Verdict: VerdictPending}},
		{"role: both succeeded", moveFacts{Cluster: true, SendState: StateSucceeded, RecvState: StateSucceeded}, verdict{Verdict: VerdictMoved}},
		{"role: send succeeded, receive waits", moveFacts{Cluster: true, SendState: StateSucceeded, RecvOpen: true, RecvState: StateRunning}, verdict{Verdict: VerdictPending}},
		{"role: send failed, no reads", moveFacts{Cluster: true, SendState: StateFailed, RecvOpen: true, RecvState: StateRunning}, verdict{Verdict: VerdictPending, ReadA: true, ReadB: true}},
		{"role: quick move failed after the handover", moveFacts{Cluster: true, SendState: StateFailed, RecvState: StateSucceeded, A: gone, B: offA}, verdict{Verdict: VerdictMoved}},
		{"role: stayed on the owner node", moveFacts{Cluster: true, SendState: StateFailed, RecvOpen: true, RecvState: StateRunning, A: offA, B: gone}, verdict{Verdict: VerdictNotMoved}},
		{"role: both list it", moveFacts{Cluster: true, SendState: StateFailed, RecvState: StateFailed, A: onA, B: onA}, verdict{Verdict: VerdictUnresolved}},
		{"role: on neither node", moveFacts{Cluster: true, SendState: StateAbandoned, RecvOpen: true, RecvState: StateRunning, A: gone, B: gone}, verdict{Verdict: VerdictUnresolved, Critical: true}},
	} {
		if got := judgeMove(c.f); got != c.want {
			t.Errorf("%s: %+v, want %+v", c.name, got, c.want)
		}
	}
}

func TestHostSightText(t *testing.T) {
	for h, want := range map[hostSight]string{
		{}: "A has not been read since",
		{Fresh: true, Listed: true, Running: true}: "A shows it running",
		{Fresh: true, Listed: true}:                "A shows it, not running",
		{Fresh: true, Whole: true}:                 "A does not show it",
		{Fresh: true}:                              "A has more virtual machines than its list holds, and the list does not show it",
	} {
		if got := h.text("A"); got != want {
			t.Errorf("%+v: %q", h, got)
		}
	}
}

func TestBindValue(t *testing.T) {
	for in, want := range map[any]string{
		`D:\VMs\Guest-1\`:                      `d:\vms\guest-1`,
		" D:/VMs/x/ ":                          "d:/vms/x",
		"11111111-AAAA-4111-8111-111111111111": "11111111-aaaa-4111-8111-111111111111",
		nil:                                    "",
		int64(3):                               "3",
	} {
		if got := bindValue(in); got != want {
			t.Errorf("%v: %q, want %q", in, got, want)
		}
	}
}

func TestAwaitingNow(t *testing.T) {
	for steps, want := range map[string]bool{
		`[{"name":"folder","state":"done"},{"name":"await","state":"running","await":true}]`:    true,
		`[{"name":"folder","state":"skipped"},{"name":"await","state":"running","await":true}]`: true,
		`[{"name":"folder","state":"running"},{"name":"await","state":"pending","await":true}]`: false,
		`[{"name":"folder","state":"done"},{"name":"await","state":"starting","await":true}]`:   false,
		`[{"name":"folder","state":"done"},{"name":"move","state":"running"}]`:                  false,
		`[{"name":"folder","state":"done"},{"name":"await","state":"done","await":true}]`:       false,
		`null`: false,
		`{}`:   false,
	} {
		if got := awaitingNow(json.RawMessage(steps)); got != want {
			t.Errorf("%s: %v", steps, got)
		}
	}
}

func TestPairOf(t *testing.T) {
	r := &Record{Detail: json.RawMessage(`{"pairOpId":"x","role":"receive","bind":{"vmId":"a"}}`)}
	if d, ok := pairOf(r); !ok || d.Role != winmod.PairReceive || d.Bind["vmId"] != "a" {
		t.Errorf("%+v %v", d, ok)
	}
	for _, detail := range []string{`{}`, `{"pairOpId":"x"}`, `{"pairOpId":"x","role":"relay"}`, `{"role":"send"}`, `[`} {
		if _, ok := pairOf(&Record{Detail: json.RawMessage(detail)}); ok {
			t.Errorf("%s is a half", detail)
		}
	}
	if _, ok := pairOf(nil); ok {
		t.Error("nil is a half")
	}
}

func TestPairExempt(t *testing.T) {
	id := uuid.New()
	send := winmod.OperationRequest{Action: winmod.Action{Pair: &winmod.PairSpec{Role: winmod.PairSend}}, Params: map[string]any{"pairOpId": id.String()}}
	if pairExempt(send) != id {
		t.Error("a send does not exempt its receive")
	}
	recv := send
	recv.Action.Pair = &winmod.PairSpec{Role: winmod.PairReceive}
	if pairExempt(recv) != uuid.Nil {
		t.Error("a receive exempts its send")
	}
	if pairExempt(winmod.OperationRequest{Params: map[string]any{"pairOpId": id.String()}}) != uuid.Nil {
		t.Error("an action that is no half exempts a record")
	}
	send.Params["pairOpId"] = "nope"
	if pairExempt(send) != uuid.Nil {
		t.Error("a bad ID exempts a record")
	}
}
