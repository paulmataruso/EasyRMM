// Package officepayload keeps the server's copy of Microsoft Office's
// Click-to-Run files, the "From EasyRMM" source of an Office deployment. One
// payload is one channel build, one bitness and a set of languages. The server
// downloads it once from Microsoft's CDN, resumes after a break, checks every
// file's size against the CDN's and records its SHA-256, and serves it to the
// agents of computers that install from it. The files are public Microsoft
// content; nothing about an organization is stored here.
package officepayload

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/office"
)

// States of a payload.
const (
	StateQueued      = "queued"
	StateDownloading = "downloading"
	StateReady       = "ready"
	StateFailed      = "failed"
)

// Limits.
const (
	// DefaultMaxBytes is how much the cache may hold: room for a few builds.
	DefaultMaxBytes int64 = 40 << 30
	// KeepUnused is how long a payload nobody asked for is kept.
	KeepUnused = 30 * 24 * time.Hour
	// idleLimit is how long a download may deliver nothing before it is cut.
	idleLimit = 3 * time.Minute
	// reserve is the free space left on the disk after a download.
	reserve int64 = 2 << 30
)

// retryWait is the pause before a failed request or download is tried again (times the try's number); tests shorten it.
var retryWait = 5 * time.Second

// File is one file of a ready payload.
type File struct {
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

// Payload is one row.
type Payload struct {
	ID         uuid.UUID `json:"id"`
	Channel    string    `json:"channel"`
	Edition    string    `json:"edition"`
	Build      string    `json:"build"`
	Languages  []string  `json:"languages"`
	State      string    `json:"state"`
	TotalBytes int64     `json:"totalBytes"`
	DoneBytes  int64     `json:"doneBytes"`
	Error      string    `json:"error,omitempty"`
	UpdatedAt  time.Time `json:"updatedAt"`
	Files      []File    `json:"-"`
}

// Service downloads and serves payloads.
type Service struct {
	db  *database.DB
	dir string
	log *slog.Logger
	// base is the CDN's address; tests point it at a local server.
	base     string
	client   *http.Client
	maxBytes int64
	wake     chan struct{}
	free     func(string) (int64, bool)
	now      func() time.Time
	busy     atomic.Bool
}

// New makes the service; dir holds the files and is created on first use.
func New(db *database.DB, dir string, log *slog.Logger) *Service {
	return &Service{db: db, dir: dir, log: log, base: office.CDNBase, maxBytes: DefaultMaxBytes,
		client: &http.Client{Transport: &http.Transport{Proxy: http.ProxyFromEnvironment, ResponseHeaderTimeout: time.Minute, TLSHandshakeTimeout: 30 * time.Second}},
		wake:   make(chan struct{}, 1), free: freeSpace, now: time.Now}
}

const columns = `id, channel, edition, build, languages, state, files, total_bytes, done_bytes, error, updated_at`

func scan(row pgx.Row) (*Payload, error) {
	var p Payload
	var files []byte
	if err := row.Scan(&p.ID, &p.Channel, &p.Edition, &p.Build, &p.Languages, &p.State, &files, &p.TotalBytes, &p.DoneBytes, &p.Error, &p.UpdatedAt); err != nil {
		return nil, err
	}
	return &p, json.Unmarshal(files, &p.Files)
}

// normalize checks and orders the request: the same languages in any order are one payload.
func normalize(channel, edition, build string, langs []string) ([]string, error) {
	if office.CDNFolder(channel) == "" {
		return nil, apperr.Invalid("office.channel", "That channel has no Office files to keep.")
	}
	if edition != "32" && edition != "64" {
		return nil, apperr.Invalid("office.edition", "Choose 32-bit or 64-bit.")
	}
	out := make([]string, 0, len(langs))
	for _, l := range langs {
		out = append(out, strings.ToLower(l))
	}
	slices.Sort(out)
	if _, ok := office.PayloadFiles(edition, build, out); !ok {
		return nil, apperr.Invalid("office.source", "The build or the languages cannot be kept on this server.")
	}
	return out, nil
}

// RetryAfter is how long a failed payload waits before a request queues it again on its own; an operator's
// retry (force) does not wait.
const RetryAfter = 15 * time.Minute

// Ensure makes sure the payload is kept: it queues the download when it is not there and
// returns its row. A failed payload stays failed, so that its reason can be shown, until RetryAfter has passed or force is set.
func (s *Service) Ensure(ctx context.Context, channel, edition, build string, langs []string, force bool) (*Payload, error) {
	langs, err := normalize(channel, edition, build, langs)
	if err != nil {
		return nil, err
	}
	var p *Payload
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		p, err = scan(tx.QueryRow(ctx, `INSERT INTO office_payloads (channel, edition, build, languages) VALUES ($1, $2, $3, $4)
			ON CONFLICT (channel, edition, build, languages) DO UPDATE SET last_used_at = now(),
				state = CASE WHEN office_payloads.state = 'failed' AND ($5 OR office_payloads.updated_at < now() - make_interval(secs => $6)) THEN 'queued' ELSE office_payloads.state END,
				error = CASE WHEN office_payloads.state = 'failed' AND ($5 OR office_payloads.updated_at < now() - make_interval(secs => $6)) THEN '' ELSE office_payloads.error END,
				updated_at = CASE WHEN office_payloads.state = 'failed' AND ($5 OR office_payloads.updated_at < now() - make_interval(secs => $6)) THEN now() ELSE office_payloads.updated_at END
			RETURNING `+columns, channel, edition, build, langs, force, RetryAfter.Seconds()))
		return err
	})
	if err != nil {
		return nil, err
	}
	if p.State == StateQueued {
		select {
		case s.wake <- struct{}{}:
		default:
		}
	}
	return p, nil
}

// Ready returns the manifest an Office job carries for a payload that is kept,
// or says why it is not yet: it starts the download and answers with the progress.
func (s *Service) Ready(ctx context.Context, channel, edition, build string, langs []string) (*agentproto.OfficePayload, error) {
	p, err := s.Ensure(ctx, channel, edition, build, langs, false)
	if err != nil {
		return nil, err
	}
	switch p.State {
	case StateReady:
		out := &agentproto.OfficePayload{ID: p.ID.String(), Build: p.Build}
		for _, f := range p.Files {
			out.Files = append(out.Files, agentproto.OfficePayloadFile{Name: f.Name, Size: f.Size, SHA256: f.SHA256})
		}
		return out, nil
	case StateFailed:
		return nil, apperr.Conflict("office_payload_failed", "The Office files could not be downloaded to the server: "+p.Error)
	}
	return nil, apperr.Conflict("office_payload_preparing", "The Office files are being downloaded to the server ("+progress(p)+"). Try again when they are ready.")
}

func progress(p *Payload) string {
	if p.TotalBytes <= 0 {
		return "starting"
	}
	return fmt.Sprintf("%d%% of %.1f GB", p.DoneBytes*100/p.TotalBytes, float64(p.TotalBytes)/(1<<30))
}

// List returns the payloads, newest first.
func (s *Service) List(ctx context.Context) ([]*Payload, error) {
	out := []*Payload{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+columns+` FROM office_payloads ORDER BY updated_at DESC LIMIT 200`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			p, err := scan(rows)
			if err != nil {
				return err
			}
			out = append(out, p)
		}
		return rows.Err()
	})
	return out, err
}

// Open opens one file of a ready payload for a download. A payload or a name
// that is not there, or not ready, is not found.
func (s *Service) Open(ctx context.Context, id uuid.UUID, name string) (*os.File, int64, error) {
	if !office.ValidPayloadName(name) {
		return nil, 0, apperr.NotFound()
	}
	var p *Payload
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		p, err = scan(tx.QueryRow(ctx, `UPDATE office_payloads SET last_used_at = now() WHERE id = $1 AND state = 'ready' RETURNING `+columns, id))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, 0, apperr.NotFound()
	}
	if err != nil {
		return nil, 0, err
	}
	for _, f := range p.Files {
		if f.Name == name {
			fh, err := os.Open(s.path(p, name)) //nolint:gosec // the name is in the payload's own manifest and passed ValidPayloadName
			if err != nil {
				return nil, 0, apperr.NotFound()
			}
			return fh, f.Size, nil
		}
	}
	return nil, 0, apperr.NotFound()
}

// path is where a file of a payload is kept. Files named after their build never
// change and are shared by the payloads of that build; the build list (v64.cab) does, so it is kept per payload.
func (s *Service) path(p *Payload, name string) string {
	if strings.HasPrefix(name, "Office/Data/v") && strings.Count(name, "/") == 2 && !strings.Contains(name, "_") {
		return filepath.Join(s.dir, "payloads", p.ID.String(), filepath.FromSlash(name))
	}
	return filepath.Join(s.dir, "shared", p.Channel, filepath.FromSlash(name))
}

// Run downloads queued payloads, one at a time, until ctx ends. A download that
// the server's restart interrupted is queued again and resumed.
func (s *Service) Run(ctx context.Context) {
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE office_payloads SET state = 'queued' WHERE state = 'downloading'`)
		return err
	}); err != nil {
		s.log.Warn("office payloads: resuming interrupted downloads failed", "error", err)
	}
	t := time.NewTicker(10 * time.Minute)
	defer t.Stop()
	for {
		s.Step(ctx)
		select {
		case <-ctx.Done():
			return
		case <-s.wake:
		case <-t.C:
			s.prune(ctx)
		}
	}
}

// Step downloads every queued payload now.
func (s *Service) Step(ctx context.Context) {
	if !s.busy.CompareAndSwap(false, true) {
		return
	}
	defer s.busy.Store(false)
	for ctx.Err() == nil {
		var p *Payload
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			var err error
			p, err = scan(tx.QueryRow(ctx, `UPDATE office_payloads SET state = 'downloading' WHERE id = (
				SELECT id FROM office_payloads WHERE state = 'queued' ORDER BY updated_at LIMIT 1 FOR UPDATE SKIP LOCKED) RETURNING `+columns))
			return err
		})
		if errors.Is(err, pgx.ErrNoRows) || err != nil {
			if err != nil && !errors.Is(err, pgx.ErrNoRows) {
				s.log.Warn("office payloads: reading the queue failed", "error", err)
			}
			return
		}
		files, derr := s.download(ctx, p)
		if ctx.Err() != nil {
			return
		}
		s.finish(ctx, p, files, derr)
	}
}

func (s *Service) finish(ctx context.Context, p *Payload, files []File, derr error) {
	state, msg := StateReady, ""
	if derr != nil {
		state, msg = StateFailed, sentence(derr)
		s.log.Warn("office payloads: download failed", "payload", p.ID, "build", p.Build, "error", derr)
	}
	b, _ := json.Marshal(files)
	if files == nil {
		b = []byte("[]")
	}
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE office_payloads SET updated_at = now(), state = $2, error = $3, files = $4, done_bytes = CASE WHEN $2 = 'ready' THEN total_bytes ELSE done_bytes END WHERE id = $1`,
			p.ID, state, msg, b)
		return err
	}); err != nil {
		s.log.Warn("office payloads: recording the result failed", "payload", p.ID, "error", err)
	}
}

func sentence(err error) string {
	m := err.Error()
	if m == "" {
		return "The download failed."
	}
	m = strings.ToUpper(m[:1]) + m[1:]
	if !strings.HasSuffix(m, ".") {
		m += "."
	}
	return m
}

func (s *Service) url(p *Payload, name string) string {
	return s.base + office.CDNFolder(p.Channel) + "/" + name
}

type remote struct {
	file office.PayloadFile
	size int64
}

// download keeps every file of the payload and returns the manifest.
func (s *Service) download(ctx context.Context, p *Payload) ([]File, error) {
	list, ok := office.PayloadFiles(p.Edition, p.Build, p.Languages)
	if !ok {
		return nil, errors.New("the payload names a build or language that is not offered")
	}
	var plan []remote
	var total int64
	for _, f := range list {
		size, found, err := s.head(ctx, s.url(p, f.Name))
		if err != nil {
			return nil, err
		}
		if !found {
			if f.Optional {
				continue
			}
			return nil, fmt.Errorf("the Office download server has no %s for build %s; that build may be too old or not published yet", filepath.Base(f.Name), p.Build)
		}
		if size <= 0 || size > agentproto.MaxOfficePayloadFile {
			return nil, fmt.Errorf("the Office download server gave an unexpected size for %s", filepath.Base(f.Name))
		}
		plan = append(plan, remote{file: f, size: size})
		total += size
	}
	if len(plan) > agentproto.MaxOfficePayloadFiles {
		return nil, errors.New("the payload has too many files")
	}
	var need int64
	for _, r := range plan {
		if st, err := os.Stat(s.path(p, r.file.Name)); err != nil || st.Size() != r.size {
			need += r.size
		}
	}
	if err := s.room(ctx, p, need); err != nil {
		return nil, err
	}
	s.progress(ctx, p, total, 0)
	var done int64
	var out []File
	last := time.Now()
	for _, r := range plan {
		sum, err := s.keep(ctx, p, r, func(n int64) {
			done += n
			if time.Since(last) > 5*time.Second {
				last = time.Now()
				s.progress(ctx, p, total, done)
			}
		})
		if err != nil {
			return nil, err
		}
		out = append(out, File{Name: r.file.Name, Size: r.size, SHA256: sum})
	}
	return out, nil
}

func (s *Service) progress(ctx context.Context, p *Payload, total, done int64) {
	_ = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE office_payloads SET updated_at = now(), total_bytes = $2, done_bytes = $3 WHERE id = $1`, p.ID, total, done)
		return err
	})
}

// room refuses a download that the cache's cap or the disk cannot hold, after it has dropped what nobody uses.
func (s *Service) room(ctx context.Context, p *Payload, need int64) error {
	if need <= 0 {
		return nil
	}
	if err := os.MkdirAll(s.dir, 0o750); err != nil {
		return fmt.Errorf("the server cannot keep Office files: %w", err)
	}
	s.prune(ctx)
	used := dirSize(s.dir)
	if used+need > s.maxBytes {
		return fmt.Errorf("keeping this build would take the Office files to %.0f GB, over the %.0f GB the server allows; remove an older build first", float64(used+need)/(1<<30), float64(s.maxBytes)/(1<<30))
	}
	if free, ok := s.free(s.dir); ok && free < need+reserve {
		return fmt.Errorf("the server's disk has %.1f GB free and this build needs %.1f GB", float64(free)/(1<<30), float64(need)/(1<<30))
	}
	return nil
}

func dirSize(dir string) int64 {
	var n int64
	_ = filepath.WalkDir(dir, func(_ string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			if info, err := d.Info(); err == nil {
				n += info.Size()
			}
		}
		return nil
	})
	return n
}

// prune drops payloads that nobody has asked for in KeepUnused and the
// files no remaining payload names.
func (s *Service) prune(ctx context.Context) {
	var rows []*Payload
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM office_payloads WHERE state <> 'downloading' AND last_used_at < $1`, s.now().Add(-KeepUnused)); err != nil {
			return err
		}
		r, err := tx.Query(ctx, `SELECT `+columns+` FROM office_payloads`)
		if err != nil {
			return err
		}
		defer r.Close()
		for r.Next() {
			p, err := scan(r)
			if err != nil {
				return err
			}
			rows = append(rows, p)
		}
		return r.Err()
	}); err != nil {
		return
	}
	keep := map[string]bool{}
	for _, p := range rows {
		// A payload that is still downloading names its files by plan, not
		// yet by manifest: its folders are kept whole.
		keep[filepath.Join(s.dir, "payloads", p.ID.String())] = true
		list, _ := office.PayloadFiles(p.Edition, p.Build, p.Languages)
		for _, f := range list {
			keep[s.path(p, f.Name)] = true
		}
	}
	for _, top := range []string{"payloads", "shared"} {
		_ = filepath.WalkDir(filepath.Join(s.dir, top), func(path string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() {
				return nil //nolint:nilerr // pruning is best effort
			}
			if keep[path] || partOfKept(path, keep) {
				return nil
			}
			_ = os.Remove(path) //nolint:gosec // best effort, inside the server's own payload folder
			return nil
		})
	}
}

// partOfKept: a file inside a kept payload folder, or the partial file of a kept file.
func partOfKept(path string, keep map[string]bool) bool {
	if strings.HasSuffix(path, ".part") && keep[strings.TrimSuffix(path, ".part")] {
		return true
	}
	for d := filepath.Dir(path); d != "." && d != string(filepath.Separator) && len(d) > 1; d = filepath.Dir(d) {
		if keep[d] {
			return true
		}
	}
	return false
}

// head asks Microsoft's server for a file's size; found is false for a 400 or 404, the CDN's answers for a name it does not have.
func (s *Service) head(ctx context.Context, url string) (size int64, found bool, err error) {
	var last error
	for i := 0; i < 3; i++ {
		req, rerr := http.NewRequestWithContext(ctx, http.MethodHead, url, nil)
		if rerr != nil {
			return 0, false, rerr
		}
		resp, derr := s.client.Do(req)
		if derr != nil {
			last = derr
			time.Sleep(time.Duration(i+1) * retryWait / 5)
			continue
		}
		_ = resp.Body.Close()
		switch resp.StatusCode {
		case http.StatusOK:
			return resp.ContentLength, true, nil
		case http.StatusNotFound, http.StatusBadRequest:
			return 0, false, nil
		}
		last = fmt.Errorf("the Office download server answered %d", resp.StatusCode)
		time.Sleep(time.Duration(i+1) * retryWait / 5)
	}
	return 0, false, fmt.Errorf("could not reach Microsoft's Office server: %w", last)
}

// keep makes the file be there with the CDN's size and returns its SHA-256.
// A file that is already there and has the size is hashed, not downloaded
// again; a partial one is resumed.
func (s *Service) keep(ctx context.Context, p *Payload, r remote, progress func(int64)) (string, error) {
	dst := s.path(p, r.file.Name)
	if err := os.MkdirAll(filepath.Dir(dst), 0o750); err != nil {
		return "", fmt.Errorf("the server cannot keep Office files: %w", err)
	}
	if st, err := os.Stat(dst); err == nil && st.Size() == r.size {
		progress(r.size)
		return hashFile(dst)
	}
	part := dst + ".part"
	var lastErr error
	for attempt := 0; attempt < 5; attempt++ {
		if attempt > 0 {
			select {
			case <-ctx.Done():
				return "", ctx.Err()
			case <-time.After(time.Duration(attempt) * retryWait):
			}
		}
		sum, err := s.fetch(ctx, s.url(p, r.file.Name), part, r.size, func(n int64) { progress(n) })
		if err == nil {
			if err := os.Rename(part, dst); err != nil {
				return "", err
			}
			return sum, nil
		}
		lastErr = err
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
	}
	return "", fmt.Errorf("downloading %s failed: %w", filepath.Base(r.file.Name), lastErr)
}

func hashFile(path string) (string, error) {
	f, err := os.Open(path) //nolint:gosec // a path the service built
	if err != nil {
		return "", err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// fetch downloads url into part, continuing what is there, and returns the
// SHA-256 of the whole once it has size bytes.
func (s *Service) fetch(ctx context.Context, url, part string, size int64, progress func(int64)) (string, error) {
	f, err := os.OpenFile(part, os.O_RDWR|os.O_CREATE, 0o600) //nolint:gosec // the service's own folder
	if err != nil {
		return "", err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	have, err := io.Copy(h, f) // what an earlier try left, which also positions f at its end
	if err != nil {
		return "", err
	}
	if have > 0 && have <= size {
		progress(have)
	}
	if have > size {
		if err := f.Truncate(0); err != nil {
			return "", err
		}
		_, _ = f.Seek(0, io.SeekStart)
		h.Reset()
		have = 0
	}
	if have < size {
		cctx, cancel := context.WithCancel(ctx)
		defer cancel()
		req, err := http.NewRequestWithContext(cctx, http.MethodGet, url, nil)
		if err != nil {
			return "", err
		}
		if have > 0 {
			req.Header.Set("Range", fmt.Sprintf("bytes=%d-", have))
		}
		resp, err := s.client.Do(req)
		if err != nil {
			return "", err
		}
		defer func() { _ = resp.Body.Close() }()
		if have > 0 && resp.StatusCode != http.StatusPartialContent {
			// The server ignored the range: start again rather than append the whole to a part.
			_ = f.Truncate(0)
			_, _ = f.Seek(0, io.SeekStart)
			h.Reset()
			have = 0
		}
		if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusPartialContent {
			return "", fmt.Errorf("the Office download server answered %d", resp.StatusCode)
		}
		idle := time.AfterFunc(idleLimit, cancel)
		defer idle.Stop()
		buf := make([]byte, 1<<20)
		for have < size {
			n, rerr := resp.Body.Read(buf)
			if n > 0 {
				idle.Reset(idleLimit)
				if have+int64(n) > size {
					return "", errors.New("the file is larger than Microsoft's server said")
				}
				if _, err := f.Write(buf[:n]); err != nil {
					return "", err
				}
				_, _ = h.Write(buf[:n])
				have += int64(n)
				progress(int64(n))
			}
			if rerr != nil {
				if errors.Is(rerr, io.EOF) {
					break
				}
				return "", rerr
			}
		}
	}
	if have != size {
		return "", fmt.Errorf("the file ended after %d of %d bytes", have, size)
	}
	if err := f.Sync(); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}
