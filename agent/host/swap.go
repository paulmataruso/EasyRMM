package host

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"time"
)

// The steps of SwapExecutable, as it reports them once each is done.
const (
	// SwapKept: the program at dst is at keep too.
	SwapKept = "kept"
	// SwapReplaced: the new program is at dst.
	SwapReplaced = "replaced"
)

// linkFile is os.Link; tests replace it to stand for a filesystem without
// hard links.
var linkFile = os.Link

// SwapExecutable puts the program at src in dst's place and keeps the one
// that was there at keep. A service starts the program at dst, and the
// computer may lose power between any two steps, so dst is never missing and
// never half written: the old program gets a second name (a hard link) and
// the new one is then renamed over dst in one step. Where the filesystem
// makes no hard link, keep is a copy; Windows then refuses to replace a
// program that runs, and the swap fails with dst as it was.
//
// src must be on dst's filesystem, already flushed to disk. done, when not
// nil, is told of each step as it is done.
func SwapExecutable(src, dst, keep string, done func(step string)) error {
	if err := os.Remove(keep); err != nil && !errors.Is(err, fs.ErrNotExist) {
		// Windows does not delete a program that still runs; it moves aside.
		if rerr := os.Rename(keep, fmt.Sprintf("%s-%d", keep, time.Now().UnixNano())); rerr != nil {
			return fmt.Errorf("removing an earlier previous build: %w", err)
		}
	}
	if err := linkFile(dst, keep); err != nil {
		if cerr := copyExecutable(dst, keep); cerr != nil {
			return fmt.Errorf("keeping the program that is in place: %w", cerr)
		}
	}
	if done != nil {
		syncDir(filepath.Dir(dst))
		done(SwapKept)
	}
	if err := renameOver(src, dst); err != nil {
		_ = os.Remove(keep)
		return err
	}
	syncDir(filepath.Dir(dst))
	if done != nil {
		done(SwapReplaced)
	}
	return nil
}

// copyExecutable copies src to dst, which appears whole or not at all.
func copyExecutable(src, dst string) error {
	f, err := os.Open(src) //nolint:gosec // the agent's own program
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	tmp := dst + ".tmp"
	if err := writeExecutable(tmp, f); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, dst)
}

// writeExecutable writes a program and flushes it to disk, so that a rename
// that survives a power cut never names a file whose content did not.
func writeExecutable(name string, r io.Reader) error {
	f, err := os.OpenFile(name, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755) //nolint:gosec // an executable
	if err != nil {
		return err
	}
	_, err = io.Copy(f, r)
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}
