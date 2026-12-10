package jobs

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The "From EasyRMM" Office source (agentproto/office_payload.go): an Office
// job whose signed argument names a payload has the agent fetch Microsoft's
// Click-to-Run files from the server into a folder of its own first. The
// argument is then given the folder as sourcePath, and the script writes it
// into the Office Deployment Tool's configuration. Every file is checked
// against the size and SHA-256 the signed argument names before it is used, and
// the Office Deployment Tool checks the hashes inside Microsoft's manifests
// again. The folder goes when the run ends.

// PayloadSource downloads one file of a payload; *client.Client does.
type PayloadSource interface {
	// OfficePayloadFile writes the file from the byte offset to w.
	OfficePayloadFile(ctx context.Context, id, name string, offset int64, w io.Writer) error
}

// maxPayloadBytes bounds what one payload may name in all.
const maxPayloadBytes = 16 << 30

var (
	payloadRetries = 4
	payloadBackoff = 5 * time.Second
	payloadNameRe  = regexp.MustCompile(`^Office/Data/[A-Za-z0-9._/-]{1,140}$`)
)

// WithOfficePayload wraps an executor so that an Office job that names a payload gets it staged, and everything else
// runs as before.
func WithOfficePayload(next func(context.Context, agentproto.JobPayload, string) agentproto.ResultRequest, src PayloadSource) func(context.Context, agentproto.JobPayload, string) agentproto.ResultRequest {
	return func(ctx context.Context, p agentproto.JobPayload, workRoot string) agentproto.ResultRequest {
		req, enc, ok := officePayloadRequest(p)
		if !ok {
			return next(ctx, p, workRoot)
		}
		start := time.Now()
		fail := func(msg string) agentproto.ResultRequest {
			now := time.Now().UTC()
			return agentproto.ResultRequest{Status: agentproto.RunFailed, Error: msg, StartedAt: start.UTC(), FinishedAt: now, AgentVersion: AgentVersion}
		}
		if src == nil {
			return fail("This agent cannot fetch the Office files from the server.")
		}
		dir, err := stageDir(workRoot, req.Payload.ID)
		if err != nil {
			return fail("Could not prepare a folder for the Office files: " + sentence(err.Error()))
		}
		// Staging may take most of the job's time but not all of it: the script still needs its own.
		budget := time.Duration(p.TimeoutSeconds)*time.Second - 20*time.Minute
		if budget < time.Minute {
			budget = time.Minute
		}
		sctx, cancel := context.WithTimeout(ctx, budget)
		err = stagePayload(sctx, src, req.Payload, dir)
		cancel()
		if err != nil {
			if ctx.Err() != nil {
				return stopped(agentproto.ResultRequest{StartedAt: start.UTC(), AgentVersion: AgentVersion}, ctx, p.TimeoutSeconds)
			}
			// What was fetched stays for the next try, which resumes.
			return fail("Could not fetch the Office files from the server: " + sentence(err.Error()))
		}
		defer func() { _ = os.RemoveAll(dir) }()
		left := p.TimeoutSeconds - int(time.Since(start).Seconds())
		arg, err := withSourcePath(enc, req.raw, dir, left)
		if err != nil {
			return fail("Could not prepare the Office request: " + sentence(err.Error()))
		}
		q := p
		q.Args = append([]string{arg}, p.Args[1:]...)
		q.TimeoutSeconds = max(left, 60)
		return next(ctx, q, workRoot)
	}
}

type officeRequest struct {
	Payload *agentproto.OfficePayload `json:"payload"`
	raw     map[string]json.RawMessage
}

// officePayloadRequest reads an Office job's argument: ok is false for any other job. enc says whether the
// argument was base64 of the JSON (as the server sends it) or the JSON itself.
func officePayloadRequest(p agentproto.JobPayload) (req officeRequest, enc bool, ok bool) {
	if p.Shell != agentproto.ShellPowerShell || len(p.Args) == 0 || !strings.Contains(p.Script, "Invoke-OfficeMain") {
		return req, false, false
	}
	text := strings.TrimSpace(p.Args[0])
	if !strings.HasPrefix(text, "{") {
		b, err := base64.StdEncoding.DecodeString(text)
		if err != nil {
			return req, false, false
		}
		text, enc = string(b), true
	}
	if json.Unmarshal([]byte(text), &req.raw) != nil {
		return req, false, false
	}
	if rawPayload, has := req.raw["payload"]; !has || json.Unmarshal(rawPayload, &req.Payload) != nil || req.Payload == nil {
		return req, false, false
	}
	return req, enc, true
}

// withSourcePath returns the argument with the folder the files were staged in and the time that is left.
func withSourcePath(enc bool, raw map[string]json.RawMessage, dir string, seconds int) (string, error) {
	out := map[string]json.RawMessage{}
	for k, v := range raw {
		if k != "payload" { // the script has no use for the manifest
			out[k] = v
		}
	}
	d, _ := json.Marshal(dir)
	out["sourcePath"] = d
	if _, has := raw["timeoutSeconds"]; has {
		t, _ := json.Marshal(max(seconds, 60))
		out["timeoutSeconds"] = t
	}
	b, err := json.Marshal(out)
	if err != nil {
		return "", err
	}
	if enc {
		return base64.StdEncoding.EncodeToString(b), nil
	}
	return string(b), nil
}

// stageDir is the folder a payload is staged in: named by the payload so that a retry finds what the last try fetched.
func stageDir(workRoot, id string) (string, error) {
	if _, err := uuid.Parse(id); err != nil {
		return "", errors.New("the payload's id is not valid")
	}
	dir := filepath.Join(workRoot, "office-"+id[:8])
	return dir, os.MkdirAll(dir, 0o700)
}

// validatePayload holds the manifest to what the agent accepts before anything is fetched.
func validatePayload(pl *agentproto.OfficePayload) error {
	if len(pl.Files) == 0 || len(pl.Files) > agentproto.MaxOfficePayloadFiles {
		return errors.New("the payload names no files or too many")
	}
	var total int64
	seen := map[string]bool{}
	for _, f := range pl.Files {
		clean := path.Clean(f.Name)
		switch {
		case !payloadNameRe.MatchString(f.Name), clean != f.Name, strings.Contains(f.Name, ".."):
			return fmt.Errorf("the file name %q is not one the agent accepts", f.Name)
		case seen[f.Name]:
			return fmt.Errorf("the file %q is named twice", f.Name)
		case f.Size < 1 || f.Size > agentproto.MaxOfficePayloadFile, len(f.SHA256) != 64:
			return fmt.Errorf("the file %q has a size or hash the agent does not accept", f.Name)
		}
		if _, err := hex.DecodeString(f.SHA256); err != nil {
			return fmt.Errorf("the file %q has a hash the agent does not accept", f.Name)
		}
		seen[f.Name] = true
		if total += f.Size; total > maxPayloadBytes {
			return errors.New("the payload is larger than the agent accepts")
		}
	}
	return nil
}

// stagePayload fetches every file into dir, resuming a partial file, and checks each one's size and hash.
func stagePayload(ctx context.Context, src PayloadSource, pl *agentproto.OfficePayload, dir string) error {
	if err := validatePayload(pl); err != nil {
		return err
	}
	for _, f := range pl.Files {
		dst := filepath.Join(dir, filepath.FromSlash(f.Name))
		if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
			return err
		}
		if ok, _ := fileMatches(dst, f); ok {
			continue
		}
		var last error
		for try := 0; try <= payloadRetries; try++ {
			if try > 0 {
				select {
				case <-ctx.Done():
					return ctx.Err()
				case <-time.After(time.Duration(try) * payloadBackoff):
				}
			}
			if last = fetchPayloadFile(ctx, src, pl.ID, f, dst); last == nil {
				break
			}
			if ctx.Err() != nil {
				return ctx.Err()
			}
		}
		if last != nil {
			return fmt.Errorf("%s: %w", path.Base(f.Name), last)
		}
	}
	return nil
}

// fileMatches reports whether dst is the file the manifest names.
func fileMatches(dst string, f agentproto.OfficePayloadFile) (bool, error) {
	st, err := os.Stat(dst)
	if err != nil || st.Size() != f.Size {
		return false, err
	}
	sum, err := hashOf(dst)
	return err == nil && sum == f.SHA256, err
}

func hashOf(p string) (string, error) {
	fh, err := os.Open(p) //nolint:gosec // inside the run's own staging folder
	if err != nil {
		return "", err
	}
	defer func() { _ = fh.Close() }()
	h := sha256.New()
	if _, err := io.Copy(h, fh); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// fetchPayloadFile downloads one file to dst through dst+".part", continuing from what the part holds.
func fetchPayloadFile(ctx context.Context, src PayloadSource, id string, f agentproto.OfficePayloadFile, dst string) error {
	part := dst + ".part"
	out, err := os.OpenFile(part, os.O_RDWR|os.O_CREATE, 0o600) //nolint:gosec // inside the run's own staging folder
	if err != nil {
		return err
	}
	closed := false
	defer func() {
		if !closed {
			_ = out.Close()
		}
	}()
	have, err := out.Seek(0, io.SeekEnd)
	if err != nil {
		return err
	}
	if have > f.Size {
		if err := out.Truncate(0); err != nil {
			return err
		}
		have = 0
	}
	if have < f.Size {
		// One byte more than is wanted, so that a longer body is seen as one.
		w := &limitWriter{w: out, left: f.Size - have + 1}
		if err := src.OfficePayloadFile(ctx, id, f.Name, have, w); err != nil {
			return err
		}
	}
	if err := out.Sync(); err != nil {
		return err
	}
	closed = true
	if err := out.Close(); err != nil {
		return err
	}
	if st, err := os.Stat(part); err != nil || st.Size() != f.Size {
		_ = os.Remove(part)
		return errors.New("the downloaded file is not the size the job names")
	}
	sum, err := hashOf(part)
	if err != nil {
		return err
	}
	if sum != f.SHA256 {
		_ = os.Remove(part)
		return fmt.Errorf("the downloaded file's SHA-256 is %s, not %s", sum, f.SHA256)
	}
	return os.Rename(part, dst)
}
