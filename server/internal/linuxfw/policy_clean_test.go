package linuxfw

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/changes"
)

// The server names only changes it has closed, and long enough ago that it has read the host's last word.
func TestCleanWordsNameOnlySettledChanges(t *testing.T) {
	now := time.Now()
	old, fresh := now.Add(-time.Hour), now.Add(-time.Minute)
	mk := func(status string, closed *time.Time, open bool) changes.Change {
		return changes.Change{ID: uuid.New(), Status: status, ClosedAt: closed, Open: open}
	}
	kept, reverted, undone, refused := mk("kept", &old, false), mk("reverted", &old, false), mk("undone", &old, false), mk("refused", &old, false)
	for _, ch := range []changes.Change{
		mk("armed", nil, true), mk("reverting", nil, true), mk("revert_failed", &old, false), mk("unknown", &old, false),
		mk("kept", &fresh, false), mk("kept", nil, false), mk("previewed", nil, false),
	} {
		if got := cleanWords([]changes.Change{ch}, now); len(got) != 0 {
			t.Errorf("a change in state %s (closed %v) was named: %v", ch.Status, ch.ClosedAt, got)
		}
	}
	got := cleanWords([]changes.Change{kept, reverted, undone, refused}, now)
	if len(got) != 4 || got[0] != "p-clean="+kept.ID.String() {
		t.Errorf("the settled changes: %v", got)
	}
}

// The host drops the record of a change it was told is settled, and of nothing else.
func TestPolicyScriptCleansSettledRecordsOnly(t *testing.T) {
	l := newLab(t)
	l.listen(22)
	rec := func(op string) string { return filepath.Join(l.env.Base, op) }
	// One change that was reverted, one that was kept, and one that is open.
	reverted, kept, open := uuid.NewString(), uuid.NewString(), uuid.NewString()
	words := func(op string) []string { return l.wordsBase(op, "p-allow=tcp|22|any|") }
	if r := l.result(append([]string{ActionPolicyApply}, words(reverted)...)...); !r.OK {
		t.Fatalf("apply: %+v", r)
	}
	l.fire(reverted)
	if r := l.result(append([]string{ActionPolicyApply}, words(kept)...)...); !r.OK {
		t.Fatalf("apply: %+v", r)
	}
	if r := l.result(ActionPolicyKeep, "p-op="+kept); !r.OK {
		t.Fatalf("keep: %+v", r)
	}
	undo := uuid.NewString()
	if r := l.result(ActionPolicyUndo, "p-op="+undo, "p-window=120"); !r.OK {
		t.Fatalf("undo: %+v", r)
	}
	if r := l.result(ActionPolicyKeep, "p-op="+undo); !r.OK {
		t.Fatalf("keep undo: %+v", r)
	}
	for _, op := range []string{reverted, kept, undo} {
		if !l.env.Exists(rec(op)) {
			t.Fatalf("the record of %s is gone before the server said it is settled", op)
		}
	}
	// Not named: nothing goes (the host's own rule keeps records for seven days).
	if r := l.result(append([]string{ActionPolicyApply}, words(open)...)...); !r.OK {
		t.Fatalf("apply: %+v", r)
	}
	for _, op := range []string{reverted, kept, undo} {
		if !l.env.Exists(rec(op)) {
			t.Errorf("the record of %s was removed although the server did not name it", op)
		}
	}
	// Named: the settled ones go; the open change and an invented ID are left alone.
	l.fire(open)
	next := uuid.NewString()
	args := append([]string{ActionPolicyApply}, words(next)...)
	args = append(args, "p-clean="+reverted, "p-clean="+kept, "p-clean="+undo, "p-clean="+next, "p-clean="+uuid.NewString())
	if r := l.result(args...); !r.OK {
		t.Fatalf("apply: %+v", r)
	}
	for _, op := range []string{reverted, kept, undo} {
		if l.env.Exists(rec(op)) {
			t.Errorf("the record of the settled change %s is still there", op)
		}
	}
	if !l.env.Exists(rec(next)) || !l.env.Exists(rec(open)) {
		t.Error("a record that was not named, or the change being made, was removed")
	}
	// A record that is still armed is never removed, even when it is named.
	cur := uuid.NewString()
	l.fire(next)
	if r := l.result(append([]string{ActionPolicyApply}, words(cur)...)...); !r.OK {
		t.Fatalf("apply: %+v", r)
	}
	l.fire(cur)
	if r := l.result(append(append([]string{ActionPolicyApply}, words(uuid.NewString())...), "p-clean="+cur)...); !r.OK {
		t.Fatalf("apply: %+v", r)
	}
	if l.env.Exists(rec(cur)) {
		t.Error("a reverted change that was named is still there")
	}
}

// After a kept undo nothing of the policy's own state is left, not even its folder.
func TestPolicyScriptLeavesNoStateFolderAfterUndo(t *testing.T) {
	l := newLab(t)
	l.listen(22)
	op, undo := uuid.NewString(), uuid.NewString()
	if r := l.result(append([]string{ActionPolicyApply}, l.wordsBase(op, "p-allow=tcp|22|any|")...)...); !r.OK {
		t.Fatalf("apply: %+v", r)
	}
	if r := l.result(ActionPolicyKeep, "p-op="+op); !r.OK {
		t.Fatalf("keep: %+v", r)
	}
	if !l.env.Exists(filepath.Join(l.state, "policy.json")) {
		t.Fatal("no record of the kept policy")
	}
	if r := l.result(ActionPolicyUndo, "p-op="+undo, "p-window=120"); !r.OK {
		t.Fatalf("undo: %+v", r)
	}
	if r := l.result(ActionPolicyKeep, "p-op="+undo); !r.OK {
		t.Fatalf("keep undo: %+v", r)
	}
	if _, err := os.Stat(l.state); !os.IsNotExist(err) {
		t.Errorf("the state folder is still there after the undo: %v", err)
	}
	// Something of FW2's in the folder stays.
	if err := os.MkdirAll(l.state, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(l.state, "saved.nft"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	op2, undo2 := uuid.NewString(), uuid.NewString()
	l.result(append([]string{ActionPolicyApply}, l.wordsBase(op2, "p-allow=tcp|22|any|")...)...)
	l.result(ActionPolicyKeep, "p-op="+op2)
	l.result(ActionPolicyUndo, "p-op="+undo2, "p-window=120")
	l.result(ActionPolicyKeep, "p-op="+undo2)
	if !l.env.Exists(filepath.Join(l.state, "saved.nft")) {
		t.Error("the folder was removed although it holds another file")
	}
}
