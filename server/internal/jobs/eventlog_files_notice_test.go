package jobs

import (
	"context"
	"testing"
)

type fakeNotices struct{ open map[string]bool }

func (f *fakeNotices) RaisePlatformNotice(_ context.Context, kind, _, _, _ string) error {
	f.open[kind] = true
	return nil
}

func (f *fakeNotices) ResolvePlatformNotice(_ context.Context, kind, _ string) error {
	delete(f.open, kind)
	return nil
}

func TestFilesNoticeFollowsTheShareOfTheLimit(t *testing.T) {
	n := &fakeNotices{open: map[string]bool{}}
	s := &Service{notices: n}
	ctx := context.Background()
	step := func(used int64, wantNear, wantFull bool) {
		t.Helper()
		if err := s.applyFilesNotice(ctx, used, 100); err != nil {
			t.Fatal(err)
		}
		if n.open[NoticeFilesNearFull] != wantNear || n.open[NoticeFilesFull] != wantFull {
			t.Fatalf("used %d: %v", used, n.open)
		}
	}
	step(79, false, false)
	step(80, true, false)
	step(99, true, false)
	step(100, false, true)
	step(50, false, false)
}
