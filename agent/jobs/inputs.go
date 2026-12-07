package jobs

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Support files and large inputs of a script run (WP-M2).
//
// A support file travels inside the signed job (JobPayload.Files) and is
// written beside the script. A large input (JobPayload.Inputs) is fetched from
// the server, chunk by chunk, for this run only, and checked against the size
// and SHA-256 the signed job names, before the script starts. Both live in the
// run's own private folder and go with it.

// inputsFolder is the name of the folder of fetched inputs inside a run's own
// folder (EASYRMM_JOB_INPUTS).
const inputsFolder = "inputs"

// inputFetcher fetches one chunk of an input of a run.
type inputFetcher interface {
	DownloadInputChunk(ctx context.Context, runID, name string, index int) ([]byte, error)
}

type fetcherKey struct{}

// withFetcher gives Execute the way to fetch a run's inputs; without it a run
// that names inputs fails.
func withFetcher(ctx context.Context, f inputFetcher) context.Context {
	return context.WithValue(ctx, fetcherKey{}, f)
}

func fetcherFrom(ctx context.Context) inputFetcher {
	f, _ := ctx.Value(fetcherKey{}).(inputFetcher)
	return f
}

// reserved names a support file or an input may not take: what a run's own
// folder already holds.
func reserved(name string) bool {
	for _, r := range []string{"script", "script.ps1", "script.cmd", filesFolder, inputsFolder} {
		if strings.EqualFold(name, r) {
			return true
		}
	}
	return false
}

// writeSupportFiles writes a job's support files in dir, after checking each
// against the SHA-256 the signed job carries.
func writeSupportFiles(dir string, files []agentproto.JobFile) error {
	if len(files) > agentproto.MaxJobFiles {
		return fmt.Errorf("the job carries %d support files; at most %d are accepted", len(files), agentproto.MaxJobFiles)
	}
	seen := map[string]bool{}
	for _, f := range files {
		key := strings.ToLower(f.Name)
		switch {
		case !agentproto.ValidFileName(f.Name), reserved(f.Name):
			return fmt.Errorf("the support file name %q is not one the agent accepts", f.Name)
		case seen[key]:
			return fmt.Errorf("the support file %q is named twice", f.Name)
		case len(f.Content) == 0 || len(f.Content) > agentproto.MaxJobFileBytes:
			return fmt.Errorf("the support file %q is empty or too large", f.Name)
		}
		seen[key] = true
		sum := sha256.Sum256(f.Content)
		if hex.EncodeToString(sum[:]) != f.SHA256 {
			return fmt.Errorf("the support file %q does not match its SHA-256", f.Name)
		}
		if err := os.WriteFile(filepath.Join(dir, f.Name), f.Content, 0o600); err != nil {
			return fmt.Errorf("could not write the support file %q: %w", f.Name, err)
		}
	}
	return nil
}

// fetchRetries and fetchBackoff are as uploadRetries and uploadBackoff, for
// one chunk of an input.
var (
	fetchRetries = 4
	fetchBackoff = 2 * time.Second
)

// fetchInputs fetches each input into dir, a chunk at a time, writing to a
// file that is renamed only when the whole matches its size and SHA-256. An
// input that fails leaves nothing behind.
func fetchInputs(ctx context.Context, f inputFetcher, runID, dir string, inputs []agentproto.JobInput) error {
	if len(inputs) == 0 {
		return nil
	}
	if f == nil {
		return errors.New("this agent cannot fetch the job's inputs")
	}
	if len(inputs) > agentproto.MaxJobInputs {
		return fmt.Errorf("the job names %d inputs; at most %d are accepted", len(inputs), agentproto.MaxJobInputs)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	seen := map[string]bool{}
	for _, in := range inputs {
		key := strings.ToLower(in.Name)
		switch {
		case !agentproto.ValidFileName(in.Name), seen[key]:
			return fmt.Errorf("the input name %q is not one the agent accepts", in.Name)
		case in.Size < 1 || in.Size > agentproto.MaxFileUploadBytes, len(in.SHA256) != 64:
			return fmt.Errorf("the input %q has a size or hash the agent does not accept", in.Name)
		}
		seen[key] = true
		if err := fetchInput(ctx, f, runID, dir, in); err != nil {
			return fmt.Errorf("could not fetch the input %q: %w", in.Name, err)
		}
	}
	return nil
}

func fetchInput(ctx context.Context, f inputFetcher, runID, dir string, in agentproto.JobInput) (err error) {
	part := filepath.Join(dir, in.Name+".part")
	out, err := os.OpenFile(part, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600) //nolint:gosec // a name checked by ValidFileName, in the run's own folder
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			_ = out.Close()
			_ = os.Remove(part)
		}
	}()
	h := sha256.New()
	total := int((in.Size + agentproto.FileChunk - 1) / agentproto.FileChunk)
	var got int64
	for i := 0; i < total; i++ {
		want := int64(agentproto.FileChunk)
		if i == total-1 {
			want = in.Size - int64(total-1)*agentproto.FileChunk
		}
		b, err := fetchChunk(ctx, f, runID, in.Name, i)
		if err != nil {
			return err
		}
		if int64(len(b)) != want {
			return fmt.Errorf("chunk %d has %d bytes, not %d", i, len(b), want)
		}
		_, _ = h.Write(b)
		if _, err := out.Write(b); err != nil {
			return err
		}
		got += int64(len(b))
	}
	if got != in.Size || hex.EncodeToString(h.Sum(nil)) != in.SHA256 {
		return errors.New("it arrived changed: its size or SHA-256 differs from what the job names")
	}
	if err := out.Close(); err != nil {
		return err
	}
	return os.Rename(part, filepath.Join(dir, in.Name))
}

// fetchChunk fetches one chunk, trying again unless the answer will not change.
func fetchChunk(ctx context.Context, f inputFetcher, runID, name string, idx int) ([]byte, error) {
	var err error
	for try := 0; try < fetchRetries; try++ {
		var b []byte
		if b, err = f.DownloadInputChunk(ctx, runID, name, idx); err == nil {
			return b, nil
		}
		switch client.Code(err) {
		case "run_not_found", "file_invalid":
			return nil, err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(fetchBackoff << try):
		}
	}
	return nil, err
}
