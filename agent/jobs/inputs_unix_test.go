//go:build unix

package jobs

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// recordingUploader keeps what a run sent, whole.
type recordingUploader struct {
	mu    sync.Mutex
	files map[string][]byte
	runs  map[string]bool
	err   error
}

func (r *recordingUploader) UploadFileChunk(_ context.Context, run, name string, _, _ int, _ int64, _ string, chunk []byte) error {
	if r.err != nil {
		return r.err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.files == nil {
		r.files, r.runs = map[string][]byte{}, map[string]bool{}
	}
	r.files[name] = append(r.files[name], chunk...)
	r.runs[run] = true
	return nil
}

func TestExecuteRunsAScriptWithInputsSupportFilesAndHandsFilesBack(t *testing.T) {
	fastRetries(t)
	input := []byte(strings.Repeat("backup-bytes-", 200000)) // over two chunks
	supportContent := []byte("echo from-support-file")
	sum := sha256.Sum256(supportContent)
	p := payload("sh", `. ./helper.sh
test -f "$EASYRMM_JOB_INPUTS/ca.zip" || exit 7
wc -c < "$EASYRMM_JOB_INPUTS/ca.zip"
cp "$EASYRMM_JOB_INPUTS/ca.zip" "$EASYRMM_JOB_FILES/out.zip"
echo done > "$EASYRMM_JOB_FILES/note.txt"`)
	p.Files = []agentproto.JobFile{{Name: "helper.sh", SHA256: hex.EncodeToString(sum[:]), Content: supportContent}}
	p.Inputs = []agentproto.JobInput{inputOf("ca.zip", input)}
	up := &recordingUploader{}
	ctx := withFetcher(withUploader(context.Background(), up), &fakeFetcher{data: map[string][]byte{"ca.zip": input}})
	root := t.TempDir()
	res := Execute(ctx, p, root)
	if res.Status != agentproto.RunSucceeded {
		t.Fatalf("result %+v", res)
	}
	if !strings.Contains(res.Stdout, "from-support-file") || !strings.Contains(res.Stdout, "2600000") {
		t.Errorf("stdout %q", res.Stdout)
	}
	if string(up.files["out.zip"]) != string(input) || string(up.files["note.txt"]) != "done\n" || len(up.files) != 2 {
		t.Errorf("uploaded %d files", len(up.files))
	}
	if !up.runs[p.RunID] || len(up.runs) != 1 {
		t.Errorf("files were sent for runs %v", up.runs)
	}
	if left, _ := os.ReadDir(root); len(left) != 0 {
		t.Errorf("the run's folder, with its inputs, was left behind: %v", left)
	}
}

func TestExecuteFailsBeforeTheScriptWhenAnInputIsChangedOrThereIsNoFetcher(t *testing.T) {
	fastRetries(t)
	marker := filepath.Join(t.TempDir(), "ran")
	good := []byte("good bytes")
	p := payload("sh", "touch "+marker)
	p.Inputs = []agentproto.JobInput{inputOf("x.bin", good)}
	ctx := withFetcher(context.Background(), &fakeFetcher{data: map[string][]byte{"x.bin": []byte("evil bytes")}})
	for name, c := range map[string]context.Context{"changed": ctx, "no fetcher": context.Background()} {
		res := Execute(c, p, t.TempDir())
		if res.Status != agentproto.RunFailed || !strings.Contains(res.Error, "input") {
			t.Errorf("%s: %+v", name, res)
		}
		if _, err := os.Stat(marker); err == nil {
			t.Fatalf("%s: the script ran", name)
		}
	}
}

func TestExecuteFailsTheRunWhenAFileCannotBeSent(t *testing.T) {
	oldB := uploadBackoff
	uploadBackoff = time.Millisecond
	t.Cleanup(func() { uploadBackoff = oldB })
	up := &recordingUploader{err: &clientErr{}}
	ctx := withUploader(context.Background(), up)
	res := Execute(ctx, payload("sh", `echo data > "$EASYRMM_JOB_FILES/out.zip"`), t.TempDir())
	if res.Status != agentproto.RunFailed || !strings.Contains(res.Error, "files were not all sent") {
		t.Errorf("%+v", res)
	}
	// A script that ends in failure sends nothing.
	up = &recordingUploader{}
	res = Execute(withUploader(context.Background(), up), payload("sh", `echo data > "$EASYRMM_JOB_FILES/out.zip"; exit 2`), t.TempDir())
	if res.Status != agentproto.RunFailed || len(up.files) != 0 {
		t.Errorf("%+v uploaded %d", res, len(up.files))
	}
}

type clientErr struct{}

func (*clientErr) Error() string { return "file_refused" }
