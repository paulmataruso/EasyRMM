//go:build integration

package officepayload

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

const build = "16.0.20625.20206"

// cdn is a stand-in for officecdn.microsoft.com: the folder of one channel, with the files of the layout (payload.go),
// the language manifests of only some languages, and Range support.
type cdn struct {
	files   map[string][]byte
	gets    atomic.Int64
	cutAt   int // when > 0 the first GET of a large file stops after this many bytes
	missing map[string]bool
}

func (c *cdn) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	folder := office.CDNFolder("PerpetualVL2024")
	name := strings.TrimPrefix(r.URL.Path, "/"+folder+"/")
	body, ok := c.files[name]
	if !ok || c.missing[name] {
		http.Error(w, "no", http.StatusBadRequest)
		return
	}
	if r.Method == http.MethodGet {
		c.gets.Add(1)
	}
	if rng := r.Header.Get("Range"); rng != "" && r.Method == http.MethodGet {
		if from, err := rangeFrom(rng); err == nil && from < len(body) {
			w.Header().Set("Content-Length", strconv.Itoa(len(body)-from))
			w.WriteHeader(http.StatusPartialContent)
			_, _ = w.Write(body[from:])
			return
		}
	}
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	if r.Method == http.MethodHead {
		return
	}
	if c.cutAt > 0 && len(body) > c.cutAt {
		_, _ = w.Write(body[:c.cutAt])
		c.cutAt = 0
		if h, ok := w.(http.Hijacker); ok {
			conn, _, _ := h.Hijack()
			_ = conn.Close()
		}
		return
	}
	_, _ = w.Write(body)
}

// rangeFrom reads "bytes=N-".
func rangeFrom(rng string) (int, error) {
	return strconv.Atoi(strings.TrimSuffix(strings.TrimPrefix(rng, "bytes="), "-"))
}

func newCDN() *cdn {
	c := &cdn{files: map[string][]byte{}, missing: map[string]bool{}}
	list, _ := office.PayloadFiles("64", build, []string{"en-us", "yo-ng"})
	for i, f := range list {
		if strings.HasSuffix(f.Name, "i641033.cab") || strings.HasSuffix(f.Name, "s641033.cab") {
			c.files[f.Name] = bytes.Repeat([]byte{byte('a' + i)}, 100+i)
			continue
		}
		c.files[f.Name] = bytes.Repeat([]byte{byte('a' + i)}, 3000+i*7)
	}
	return c
}

func setup(t *testing.T) (*Service, *cdn) {
	t.Helper()
	retryWait = 10 * time.Millisecond
	inst := testdb.New(t)
	c := newCDN()
	srv := httptest.NewServer(c)
	t.Cleanup(srv.Close)
	s := New(inst.DB, t.TempDir(), slog.New(slog.NewTextHandler(io.Discard, nil)))
	s.base = srv.URL + "/"
	s.client = srv.Client()
	s.free = func(string) (int64, bool) { return 100 << 30, true }
	return s, c
}

func TestPayloadDownloadAndServe(t *testing.T) {
	s, c := setup(t)
	ctx := context.Background()

	// Not ready until it is downloaded; asking again is the same payload, in any order of languages.
	if _, err := s.Ready(ctx, "PerpetualVL2024", "64", build, []string{"yo-ng", "en-us"}); !hasCode(err, "office_payload_preparing") {
		t.Fatalf("before: %v", err)
	}
	p, err := s.Ensure(ctx, "PerpetualVL2024", "64", build, []string{"en-us", "yo-ng"}, false)
	if err != nil || p.State != StateQueued || len(p.Languages) != 2 {
		t.Fatalf("ensure: %v %+v", err, p)
	}
	if rows, _ := s.List(ctx); len(rows) != 1 {
		t.Fatalf("one payload expected: %d", len(rows))
	}
	s.Step(ctx)
	m, err := s.Ready(ctx, "PerpetualVL2024", "64", build, []string{"en-us", "yo-ng"})
	if err != nil {
		t.Fatalf("after: %v", err)
	}
	// Every file the CDN has, none it lacks (yo-ng has no language manifests there), each with its size and SHA-256.
	if len(m.Files) != 5+2+1+1 {
		var names []string
		for _, f := range m.Files {
			names = append(names, f.Name)
		}
		t.Fatalf("files: %v", names)
	}
	for _, f := range m.Files {
		want := c.files[f.Name]
		sum := sha256.Sum256(want)
		if f.Size != int64(len(want)) || f.SHA256 != hex.EncodeToString(sum[:]) {
			t.Errorf("%s: %+v", f.Name, f)
		}
	}
	id := uuid.MustParse(m.ID)
	fh, size, err := s.Open(ctx, id, "Office/Data/"+build+"/stream.x64.x-none.dat")
	if err != nil {
		t.Fatal(err)
	}
	got, _ := io.ReadAll(fh)
	_ = fh.Close()
	if size != int64(len(got)) || !bytes.Equal(got, c.files["Office/Data/"+build+"/stream.x64.x-none.dat"]) {
		t.Error("the served file is not the downloaded one")
	}
	// Only what the manifest names, only by a valid name.
	for _, n := range []string{"Office/Data/../../etc/passwd", "Office/Data/" + build + "/stream.x64.fr-fr.dat", "Office/Data/v64_nope.cab"} {
		if _, _, err := s.Open(ctx, id, n); !errors.Is(err, apperr.ErrNotFound) {
			t.Errorf("served %q: %v", n, err)
		}
	}
	if _, _, err := s.Open(ctx, uuid.New(), "Office/Data/v64.cab"); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a payload that is not there: %v", err)
	}
	// Asking again downloads nothing.
	gets := c.gets.Load()
	if _, err := s.Ready(ctx, "PerpetualVL2024", "64", build, []string{"en-us", "yo-ng"}); err != nil {
		t.Fatal(err)
	}
	s.Step(ctx)
	if c.gets.Load() != gets {
		t.Error("a ready payload was downloaded again")
	}
	// A second language set of the same build shares the build's files: only what is new is downloaded.
	if _, err := s.Ensure(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}, false); err != nil {
		t.Fatal(err)
	}
	s.Step(ctx)
	// Only the build list (v64.cab) is the payload's own: every file named after the build is shared.
	if n := c.gets.Load() - gets; n != 1 {
		t.Errorf("shared files were downloaded again: %d GETs more, want 1", n)
	}
}

func TestPayloadResumeAndFailure(t *testing.T) {
	s, c := setup(t)
	ctx := context.Background()
	big := "Office/Data/" + build + "/stream.x64.x-none.dat"
	// A connection that breaks half way: the next try continues from the partial file.
	c.cutAt = 1500
	if _, err := s.Ensure(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}, false); err != nil {
		t.Fatal(err)
	}
	s.Step(ctx)
	m, err := s.Ready(ctx, "PerpetualVL2024", "64", build, []string{"en-us"})
	if err != nil {
		t.Fatalf("after a broken connection: %v", err)
	}
	for _, f := range m.Files {
		if f.Name == big {
			sum := sha256.Sum256(c.files[big])
			if f.SHA256 != hex.EncodeToString(sum[:]) {
				t.Error("a resumed file does not have the right hash")
			}
		}
	}

	// A required file the CDN does not have: failed with a sentence, and asking again tries again.
	s2, c2 := setup(t)
	c2.missing["Office/Data/"+build+"/s640.cab"] = true
	if _, err := s2.Ensure(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}, false); err != nil {
		t.Fatal(err)
	}
	s2.Step(ctx)
	_, err = s2.Ready(ctx, "PerpetualVL2024", "64", build, []string{"en-us"})
	if !hasCode(err, "office_payload_failed") || !strings.Contains(err.Error(), "s640.cab") {
		t.Fatalf("missing file: %v", err)
	}
	// A failed payload is not tried again at every question (the console asks often); after a wait or an operator's retry it is.
	if _, err := s2.Ready(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}); !hasCode(err, "office_payload_failed") {
		t.Fatalf("a failed payload was queued again at once: %v", err)
	}
	delete(c2.missing, "Office/Data/"+build+"/s640.cab")
	if _, err := s2.Ensure(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}, true); err != nil {
		t.Fatal(err)
	}
	s2.Step(ctx)
	if _, err := s2.Ready(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}); err != nil {
		t.Fatalf("retry: %v", err)
	}

	// Disk guards: the cache's cap and the disk's free space refuse a download before it starts.
	s3, _ := setup(t)
	s3.maxBytes = 1000
	if _, err := s3.Ensure(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}, false); err != nil {
		t.Fatal(err)
	}
	s3.Step(ctx)
	if _, err := s3.Ready(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}); !hasCode(err, "office_payload_failed") || !strings.Contains(err.Error(), "allows") {
		t.Fatalf("over the cap: %v", err)
	}
	s4, _ := setup(t)
	s4.free = func(string) (int64, bool) { return 10, true }
	if _, err := s4.Ensure(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}, false); err != nil {
		t.Fatal(err)
	}
	s4.Step(ctx)
	if _, err := s4.Ready(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}); !hasCode(err, "office_payload_failed") || !strings.Contains(err.Error(), "disk") {
		t.Fatalf("disk full: %v", err)
	}

	// What is asked for must be a real channel, edition, build and language.
	for _, bad := range []struct{ ch, ed, b, l string }{
		{"Nope", "64", build, "en-us"}, {"PerpetualVL2024", "16", build, "en-us"}, {"PerpetualVL2024", "64", "x", "en-us"}, {"PerpetualVL2024", "64", build, "xx"},
	} {
		if _, err := s.Ensure(ctx, bad.ch, bad.ed, bad.b, []string{bad.l}, false); !errors.Is(err, apperr.ErrInvalid) {
			t.Errorf("accepted %+v: %v", bad, err)
		}
	}
}

func TestPayloadPrune(t *testing.T) {
	s, _ := setup(t)
	ctx := context.Background()
	if _, err := s.Ensure(ctx, "PerpetualVL2024", "64", build, []string{"en-us"}, false); err != nil {
		t.Fatal(err)
	}
	s.Step(ctx)
	count := func() int {
		n := 0
		_ = filepath.WalkDir(s.dir, func(_ string, d os.DirEntry, _ error) error {
			if d != nil && !d.IsDir() {
				n++
			}
			return nil
		})
		return n
	}
	before := count()
	if before == 0 {
		t.Fatal("nothing was kept")
	}
	// A recent payload is kept with all its files; one nobody has asked for in 30 days goes with its files.
	s.prune(ctx)
	if count() != before {
		t.Fatalf("a payload in use was pruned: %d of %d files left", count(), before)
	}
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE office_payloads SET last_used_at = now() - interval '31 days'`)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	s.prune(ctx)
	if count() != 0 {
		t.Fatalf("an unused payload's files are still there: %d", count())
	}
	if rows, _ := s.List(ctx); len(rows) != 0 {
		t.Fatalf("an unused payload is still listed: %d", len(rows))
	}
}

func hasCode(err error, code string) bool {
	var ae *apperr.Error
	return errors.As(err, &ae) && ae.Code == code
}
