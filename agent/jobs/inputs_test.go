package jobs

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

type fakeFetcher struct {
	data  map[string][]byte
	calls int
	fail  func(call int) error
	runs  []string
}

func (f *fakeFetcher) DownloadInputChunk(_ context.Context, runID, name string, index int) ([]byte, error) {
	f.calls++
	f.runs = append(f.runs, runID)
	if f.fail != nil {
		if err := f.fail(f.calls); err != nil {
			return nil, err
		}
	}
	b, ok := f.data[name]
	if !ok {
		return nil, &client.Error{Status: 404, Code: "run_not_found"}
	}
	lo := index * agentproto.FileChunk
	if lo >= len(b) {
		return nil, &client.Error{Status: 409, Code: "file_invalid"}
	}
	hi := min(lo+agentproto.FileChunk, len(b))
	return b[lo:hi], nil
}

func inputOf(name string, b []byte) agentproto.JobInput {
	sum := sha256.Sum256(b)
	return agentproto.JobInput{Name: name, SHA256: hex.EncodeToString(sum[:]), Size: int64(len(b))}
}

func fastRetries(t *testing.T) {
	t.Helper()
	oldR, oldB := fetchRetries, fetchBackoff
	fetchRetries, fetchBackoff = 3, time.Millisecond
	t.Cleanup(func() { fetchRetries, fetchBackoff = oldR, oldB })
}

func TestFetchInputsWritesTheWholeFileOnlyWhenItsHashMatches(t *testing.T) {
	fastRetries(t)
	// 64 MiB, the largest input: 64 chunks, none of them the same.
	big := make([]byte, agentproto.MaxFileUploadBytes)
	for i := range big {
		big[i] = byte(i / agentproto.FileChunk)
	}
	small := []byte("hello")
	f := &fakeFetcher{data: map[string][]byte{"ca.zip": big, "note.txt": small}}
	dir := filepath.Join(t.TempDir(), "inputs")
	if err := fetchInputs(context.Background(), f, "run-1", dir, []agentproto.JobInput{inputOf("ca.zip", big), inputOf("note.txt", small)}); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(filepath.Join(dir, "ca.zip")) //nolint:gosec // a test file
	if err != nil || !bytes.Equal(got, big) {
		t.Fatalf("the 64 MiB input differs: %v", err)
	}
	if f.calls != 64+1 {
		t.Errorf("chunk requests = %d, want 65", f.calls)
	}
	for _, r := range f.runs {
		if r != "run-1" {
			t.Fatalf("asked for the run %q, not the run's own", r)
		}
	}
	if left, _ := filepath.Glob(filepath.Join(dir, "*.part")); len(left) != 0 {
		t.Errorf("partial files left: %v", left)
	}
}

func TestFetchInputsRefusesAChangedFileAndLeavesNothing(t *testing.T) {
	fastRetries(t)
	good := bytes.Repeat([]byte("a"), agentproto.FileChunk+5)
	bad := bytes.Repeat([]byte("b"), len(good)) // same size, other bytes
	dir := filepath.Join(t.TempDir(), "inputs")
	f := &fakeFetcher{data: map[string][]byte{"x.bin": bad}}
	err := fetchInputs(context.Background(), f, "r", dir, []agentproto.JobInput{inputOf("x.bin", good)})
	if err == nil {
		t.Fatal("a file with another SHA-256 was accepted")
	}
	if entries, _ := os.ReadDir(dir); len(entries) != 0 {
		t.Errorf("left behind: %v", entries)
	}
	// A chunk of the wrong length is refused before the hash is looked at.
	f = &fakeFetcher{data: map[string][]byte{"x.bin": good[:len(good)-1]}}
	if err := fetchInputs(context.Background(), f, "r", dir, []agentproto.JobInput{inputOf("x.bin", good)}); err == nil {
		t.Fatal("a short chunk was accepted")
	}
}

func TestFetchInputsRetriesAChunkButNotAnAnswerThatWillNotChange(t *testing.T) {
	fastRetries(t)
	b := []byte("data")
	f := &fakeFetcher{data: map[string][]byte{"x.bin": b}, fail: func(call int) error {
		if call < 3 {
			return errors.New("network")
		}
		return nil
	}}
	dir := t.TempDir()
	if err := fetchInputs(context.Background(), f, "r", dir, []agentproto.JobInput{inputOf("x.bin", b)}); err != nil {
		t.Fatalf("a chunk that came on the third try: %v", err)
	}
	f = &fakeFetcher{data: map[string][]byte{}}
	if err := fetchInputs(context.Background(), f, "r", dir, []agentproto.JobInput{inputOf("y.bin", b)}); err == nil || f.calls != 1 {
		t.Errorf("run_not_found: err %v after %d calls, want one call", err, f.calls)
	}
}

func TestFetchInputsRefusesNamesSizesAndAMissingFetcher(t *testing.T) {
	fastRetries(t)
	b := []byte("data")
	good := inputOf("ok.bin", b)
	f := &fakeFetcher{data: map[string][]byte{"ok.bin": b}}
	for name, in := range map[string][]agentproto.JobInput{
		"path":       {{Name: "../x", SHA256: good.SHA256, Size: 4}},
		"dot":        {{Name: ".hidden", SHA256: good.SHA256, Size: 4}},
		"twice":      {good, {Name: "OK.bin", SHA256: good.SHA256, Size: 4}},
		"zero size":  {{Name: "z", SHA256: good.SHA256}},
		"too large":  {{Name: "z", SHA256: good.SHA256, Size: agentproto.MaxFileUploadBytes + 1}},
		"short hash": {{Name: "z", SHA256: "ab", Size: 4}},
	} {
		if err := fetchInputs(context.Background(), f, "r", t.TempDir(), in); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	many := make([]agentproto.JobInput, agentproto.MaxJobInputs+1)
	for i := range many {
		many[i] = agentproto.JobInput{Name: string(rune('a' + i)), SHA256: good.SHA256, Size: 4}
	}
	if err := fetchInputs(context.Background(), f, "r", t.TempDir(), many); err == nil {
		t.Error("more inputs than the limit were accepted")
	}
	if err := fetchInputs(context.Background(), nil, "r", t.TempDir(), []agentproto.JobInput{good}); err == nil {
		t.Error("a missing fetcher was accepted")
	}
	if err := fetchInputs(context.Background(), nil, "r", t.TempDir(), nil); err != nil {
		t.Errorf("no inputs, no fetcher: %v", err)
	}
}

func TestWriteSupportFilesChecksHashNamesAndLimits(t *testing.T) {
	dir := t.TempDir()
	content := []byte("Write-Output 'hi'")
	sum := sha256.Sum256(content)
	ok := agentproto.JobFile{Name: "lib.ps1", SHA256: hex.EncodeToString(sum[:]), Content: content}
	if err := writeSupportFiles(dir, []agentproto.JobFile{ok}); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(filepath.Join(dir, "lib.ps1")); !bytes.Equal(got, content) { //nolint:gosec // a test file
		t.Errorf("written %q", got)
	}
	changed := ok
	changed.Content = []byte("Write-Output 'bye'")
	for name, files := range map[string][]agentproto.JobFile{
		"hash":     {changed},
		"path":     {{Name: "../lib.ps1", SHA256: ok.SHA256, Content: content}},
		"script":   {{Name: "script.ps1", SHA256: ok.SHA256, Content: content}},
		"files":    {{Name: "Files", SHA256: ok.SHA256, Content: content}},
		"twice":    {ok, {Name: "LIB.ps1", SHA256: ok.SHA256, Content: content}},
		"empty":    {{Name: "e", SHA256: ok.SHA256}},
		"too big":  {{Name: "b", SHA256: ok.SHA256, Content: make([]byte, agentproto.MaxJobFileBytes+1)}},
		"too many": make([]agentproto.JobFile, agentproto.MaxJobFiles+1),
	} {
		if err := writeSupportFiles(t.TempDir(), files); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}
