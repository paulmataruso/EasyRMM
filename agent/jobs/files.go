package jobs

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Files a run hands back (ADR-0068, slice 5). A builtin writes them in the
// run's files folder (EASYRMM_JOB_FILES); after the child has ended, the agent
// uploads each in signed chunks of agentproto.FileChunk, and the server checks
// the whole against the SHA-256 it was sent before the run's result names the
// file. A file the agent cannot send is named in the run's standard error, and
// the server then finds the result's file missing.

// filesFolder is the name of the folder inside a run's own folder.
const filesFolder = "files"

// fileUploader sends one chunk of a file.
type fileUploader interface {
	UploadFileChunk(ctx context.Context, runID, name string, index, total int, size int64, sha string, chunk []byte) error
}

type uploaderKey struct{}

// withUploader gives Execute the way to send a run's files; without it a run's
// files are not sent.
func withUploader(ctx context.Context, u fileUploader) context.Context {
	return context.WithValue(ctx, uploaderKey{}, u)
}

func uploaderFrom(ctx context.Context) fileUploader {
	u, _ := ctx.Value(uploaderKey{}).(fileUploader)
	return u
}

// uploadRetries is how often one chunk is sent before the file is given up on,
// and uploadBackoff the wait between tries; tests shorten it.
var (
	uploadRetries = 4
	uploadBackoff = 2 * time.Second
)

// uploadFiles sends every file in dir and returns what went wrong, one line
// per file.
func uploadFiles(ctx context.Context, u fileUploader, runID, dir string) []string {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var problems []string
	for _, e := range entries {
		if !e.Type().IsRegular() {
			continue
		}
		if err := uploadFile(ctx, u, runID, filepath.Join(dir, e.Name()), e.Name()); err != nil {
			problems = append(problems, fmt.Sprintf("Could not send %s: %v", e.Name(), err))
		}
	}
	return problems
}

func uploadFile(ctx context.Context, u fileUploader, runID, path, name string) error {
	if !agentproto.ValidFileName(name) {
		return errors.New("the name is not one the server stores")
	}
	f, err := os.Open(path) //nolint:gosec // a file in the run's own folder
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	size, err := io.Copy(h, f)
	if err != nil {
		return err
	}
	if size == 0 || size > agentproto.MaxFileUploadBytes {
		return fmt.Errorf("its size, %d bytes, is not one the server takes", size)
	}
	sum := hex.EncodeToString(h.Sum(nil))
	total := int((size + agentproto.FileChunk - 1) / agentproto.FileChunk)
	buf := make([]byte, agentproto.FileChunk)
	for i := 0; i < total; i++ {
		n, err := f.ReadAt(buf, int64(i)*agentproto.FileChunk)
		if err != nil && !errors.Is(err, io.EOF) {
			return err
		}
		var sendErr error
		for try := 0; try < uploadRetries; try++ {
			if sendErr = u.UploadFileChunk(ctx, runID, name, i, total, size, sum, buf[:n]); sendErr == nil {
				break
			}
			// Answers that will not change are not tried again: the storage is
			// full, the run is unknown, or the file is refused.
			switch client.Code(sendErr) {
			case "storage_full", "run_not_found", "file_refused", "file_invalid":
				return sendErr
			}
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(uploadBackoff << try):
			}
		}
		if sendErr != nil {
			return sendErr
		}
	}
	return nil
}
