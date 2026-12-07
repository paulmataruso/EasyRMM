package state

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// A recovery copy that is locked for a while is made once the lock goes, by
// retrying after the waits; a failure that is not a lock is not retried.
func TestKeepRecoveryRetrying(t *testing.T) {
	exe := filepath.Join(t.TempDir(), "easyrmm-agent")
	if err := os.WriteFile(exe, []byte("build"), 0o700); err != nil {
		t.Fatal(err)
	}
	var waits []time.Duration
	oldSleep, oldRename := recoverySleep, renameFile
	t.Cleanup(func() { recoverySleep, renameFile = oldSleep, oldRename })
	recoverySleep = func(_ context.Context, d time.Duration) bool { waits = append(waits, d); return true }

	denied := &os.LinkError{Op: "rename", Err: fs.ErrPermission}
	for name, tc := range map[string]struct {
		failures  int
		err       error
		wantWaits int
		wantErr   bool
	}{
		"locked twice, then made": {2, denied, 3, false},
		"locked for good":         {99, denied, len(RecoveryBackoff), true},
		"not a lock":              {99, errors.New("disk full"), 1, true},
	} {
		t.Run(name, func(t *testing.T) {
			s := open(t)
			waits = nil
			left := tc.failures
			renameFile = func(from, to string) error {
				if left > 0 {
					left--
					return tc.err
				}
				return os.Rename(from, to)
			}
			err := s.KeepRecoveryRetrying(context.Background(), exe)
			if (err != nil) != tc.wantErr || len(waits) != tc.wantWaits {
				t.Fatalf("err %v after %d waits, want error %v after %d", err, len(waits), tc.wantErr, tc.wantWaits)
			}
			if _, statErr := os.Stat(s.RecoveryCopy(exe)); (statErr == nil) == tc.wantErr {
				t.Fatalf("recovery copy present = %v with error %v", statErr == nil, err)
			}
		})
	}
}

func TestRecoveryBackoffIsAboutTwoMinutes(t *testing.T) {
	var total time.Duration
	for _, d := range RecoveryBackoff {
		total += d
	}
	if len(RecoveryBackoff) != 5 || total != 2*time.Minute {
		t.Fatalf("%d waits adding to %v", len(RecoveryBackoff), total)
	}
}

func TestKeepRecoveryRetryingStopsWithItsContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := open(t).KeepRecoveryRetrying(ctx, "x"); !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v", err)
	}
}
