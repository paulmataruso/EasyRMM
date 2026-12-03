package jobs

import (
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

type chunkRecord struct {
	name         string
	index, total int
	size         int64
	sha          string
	n            int
}

type fakeUploader struct {
	got  []chunkRecord
	fail func(call int, rec chunkRecord) error
	n    int
}

func (f *fakeUploader) UploadFileChunk(_ context.Context, _, name string, index, total int, size int64, sha string, chunk []byte) error {
	f.n++
	rec := chunkRecord{name, index, total, size, sha, len(chunk)}
	if f.fail != nil {
		if err := f.fail(f.n, rec); err != nil {
			return err
		}
	}
	f.got = append(f.got, rec)
	return nil
}

func TestUploadFilesSendsEveryFileInChunksWithTheWholeFilesHash(t *testing.T) {
	dir := t.TempDir()
	big := make([]byte, 2*agentproto.FileChunk+10)
	for i := range big {
		big[i] = byte(i)
	}
	if err := os.WriteFile(filepath.Join(dir, "big.zip"), big, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "small.jsonl.gz"), []byte("abc"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(dir, "sub"), 0o700); err != nil {
		t.Fatal(err)
	}
	u := &fakeUploader{}
	if p := uploadFiles(context.Background(), u, "run", dir); len(p) != 0 {
		t.Fatalf("problems: %v", p)
	}
	sum := sha256.Sum256(big)
	want := []chunkRecord{
		{"big.zip", 0, 3, int64(len(big)), hex.EncodeToString(sum[:]), agentproto.FileChunk},
		{"big.zip", 1, 3, int64(len(big)), hex.EncodeToString(sum[:]), agentproto.FileChunk},
		{"big.zip", 2, 3, int64(len(big)), hex.EncodeToString(sum[:]), 10},
	}
	if len(u.got) != 4 {
		t.Fatalf("chunks: %+v", u.got)
	}
	for i, w := range want {
		if u.got[i] != w {
			t.Fatalf("chunk %d: %+v want %+v", i, u.got[i], w)
		}
	}
	if u.got[3].name != "small.jsonl.gz" || u.got[3].total != 1 || u.got[3].n != 3 {
		t.Fatalf("small: %+v", u.got[3])
	}
}

func TestUploadRetriesAChunkButNotAnAnswerThatWillNotChange(t *testing.T) {
	uploadBackoff = time.Millisecond
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.zip"), []byte("abc"), 0o600); err != nil {
		t.Fatal(err)
	}
	u := &fakeUploader{fail: func(call int, _ chunkRecord) error {
		if call < 3 {
			return errors.New("network")
		}
		return nil
	}}
	if p := uploadFiles(context.Background(), u, "run", dir); len(p) != 0 || len(u.got) != 1 {
		t.Fatalf("retry: %v %v", p, u.got)
	}
	u = &fakeUploader{fail: func(int, chunkRecord) error { return &client.Error{Status: 409, Code: "storage_full"} }}
	p := uploadFiles(context.Background(), u, "run", dir)
	if len(p) != 1 || u.n != 1 {
		t.Fatalf("storage full is final: %v after %d tries", p, u.n)
	}
	u = &fakeUploader{fail: func(int, chunkRecord) error { return errors.New("network") }}
	if p := uploadFiles(context.Background(), u, "run", dir); len(p) != 1 || u.n != uploadRetries {
		t.Fatalf("gives up: %v after %d", p, u.n)
	}
}

func TestUploadRefusesNamesAndSizesTheServerDoesNotStore(t *testing.T) {
	dir := t.TempDir()
	for name, body := range map[string][]byte{".hidden": []byte("x"), "has space.zip": []byte("x"), "empty.zip": nil} {
		if err := os.WriteFile(filepath.Join(dir, name), body, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	u := &fakeUploader{}
	if p := uploadFiles(context.Background(), u, "run", dir); len(p) != 3 || u.n != 0 {
		t.Fatalf("%v %d", p, u.n)
	}
}
