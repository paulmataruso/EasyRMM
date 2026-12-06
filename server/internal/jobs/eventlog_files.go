package jobs

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash"
	"io"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/eventrules"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Files a run hands back (ADR-0068, Export, slice 5): an .evtx of a filter, a
// file of JSON lines, a clear's backup. They arrive from the agent in signed
// chunks of 1 MiB, are kept in PostgreSQL in rows of 1 MiB and for 24 hours,
// and are served only after the download is recorded.

// Limits of the files.
const (
	// FileKeep is how long a file is kept.
	FileKeep = 24 * time.Hour
	// DefaultFilesLimit is the files kept and staged together, in bytes, unless
	// Super Administrators set another (10 GiB).
	DefaultFilesLimit = int64(10) << 30
	// FilesLimitSetting is the settings key of the deployment's limit.
	FilesLimitSetting = "eventlog.files_limit"
	// lineBufferStart is the size a line buffer starts at; a line may grow it to
	// 8 KiB and no further.
	lineBufferStart = 4096
	// A file of lines is checked in this many events at a time.
	checkBatch = 200
	// staleCheck is how long a claimed check may stay unfinished before another
	// server starts it again.
	staleCheck = 10 * time.Minute
	// maxOpenFileRuns and maxOpenFileRunsPerDevice are the file operations one
	// person has open, and one device has open (ADR-0068, Export).
	maxOpenFileRuns          = 3
	maxOpenFileRunsPerDevice = 1
)

// File statuses.
const (
	FileUploading = "uploading"
	FileStaged    = "staged"
	FileChecking  = "checking"
	FileReady     = "ready"
	FileRefused   = "refused"
)

// FileUpload says which chunk of which file a request carries.
type FileUpload struct {
	Name         string
	Index, Total int
	Size         int64
	SHA256       string
}

// errFile makes the answers the agent does not retry.
func errFile(code, msg string) error { return apperr.Conflict(code, msg) }

// FilesLimit is the deployment's limit on the files kept and staged together.
func (s *Service) FilesLimit(ctx context.Context) (int64, error) {
	var n int64
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var raw []byte
		err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, FilesLimitSetting).Scan(&raw)
		if errors.Is(err, pgx.ErrNoRows) {
			n = DefaultFilesLimit
			return nil
		}
		if err != nil {
			return err
		}
		if json.Unmarshal(raw, &n) != nil || n < 1 {
			n = DefaultFilesLimit
		}
		return nil
	})
	return n, err
}

// FilesUsage is what the files kept and staged take, in bytes, and the limit.
func (s *Service) FilesUsage(ctx context.Context) (used, limit int64, err error) {
	if limit, err = s.FilesLimit(ctx); err != nil {
		return 0, 0, err
	}
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		used, err = usedFileBytes(ctx, tx)
		return err
	})
	return used, limit, err
}

// SetFilesLimit sets the limit, in bytes, between 100 MiB and 1 TiB.
func (s *Service) SetFilesLimit(ctx context.Context, by uuid.UUID, n int64) error {
	if n < 100<<20 || n > 1<<40 {
		return apperr.Invalid("limit", "The limit is between 100 MiB and 1 TiB.")
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO settings (key, value, updated_by) VALUES ($1, to_jsonb($2::bigint), $3)
			ON CONFLICT (key) DO UPDATE SET value = excluded.value, updated_at = now(), updated_by = excluded.updated_by`,
			FilesLimitSetting, n, nullableUUID(by))
		return err
	})
}

func nullableUUID(id uuid.UUID) any {
	if id == uuid.Nil {
		return nil
	}
	return id
}

// nameAllowed says whether a run's input may hand back a file of this name: a
// file of lines is .jsonl.gz, an .evtx and a backup are .zip.
func nameAllowed(in eventrules.Input, name string) bool {
	switch {
	case in.Op == eventrules.OpClear:
		return strings.HasSuffix(name, ".zip")
	case in.Op == eventrules.OpFile && in.Format == eventrules.FileJSONL:
		return strings.HasSuffix(name, ".jsonl.gz")
	case in.Op == eventrules.OpFile && in.Format == eventrules.FileEvtx:
		return strings.HasSuffix(name, ".zip")
	}
	return false
}

// StageFile keeps one chunk of a file the agent hands back for a run of its
// device. The first chunk makes the file's row after the checks that bound
// storage: one file per run, the deployment's limit. When the last chunk is in,
// the whole is checked against the size and SHA-256 the agent said, and the file
// is staged for its result to name it. A repeated chunk is kept once.
func (s *Service) StageFile(ctx context.Context, device, run uuid.UUID, f FileUpload, data []byte) error {
	total := int((f.Size + agentproto.FileChunk - 1) / agentproto.FileChunk)
	want := int64(agentproto.FileChunk)
	if f.Index == total-1 {
		want = f.Size - int64(total-1)*agentproto.FileChunk
	}
	switch {
	case !agentproto.ValidFileName(f.Name), f.Size < 1, f.Size > agentproto.MaxFileUploadBytes, f.Total != total,
		f.Index < 0, f.Index >= f.Total, int64(len(data)) != want, len(f.SHA256) != 64 || strings.Trim(f.SHA256, "0123456789abcdef") != "":
		return errFile("file_invalid", "The chunk does not match the file it says it belongs to.")
	}
	limit, err := s.FilesLimit(ctx)
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var status string
		var org, site uuid.UUID
		var asker *uuid.UUID
		err := tx.QueryRow(ctx, `SELECT jr.status, jr.organization_id, jr.site_id, j.created_by
			FROM job_runs jr JOIN jobs j ON j.id = jr.job_id WHERE jr.id = $1 AND jr.device_id = $2 FOR UPDATE OF jr`, run, device).
			Scan(&status, &org, &site, &asker)
		if errors.Is(err, pgx.ErrNoRows) {
			return ErrRunNotFound
		}
		if err != nil {
			return err
		}
		if status != "sent" && status != "running" {
			return errFile("run_not_found", "The run is not open for files.")
		}
		var kind *string
		var raw []byte
		if err := tx.QueryRow(ctx, `SELECT job_kind, job_input FROM easyrmm_job_run_input_system($1)`, run).Scan(&kind, &raw); err != nil {
			return errFile("file_refused", "This run does not hand back a file.")
		}
		if isWinmodKind(kind) {
			return s.stageScriptFile(ctx, tx, limit, device, run, f, data)
		}
		if kind == nil || *kind != KindEventlogQuery && *kind != KindEventlogManage {
			return errFile("file_refused", "This run does not hand back a file.")
		}
		in, err := eventrules.DecodeInput(raw)
		if err != nil || !nameAllowed(in, f.Name) {
			return errFile("file_refused", "This run does not hand back a file of that name.")
		}
		var id uuid.UUID
		var cur string
		var curTotal int
		var curSize int64
		var curSHA string
		row := tx.QueryRow(ctx, `SELECT id, status, total, size, sha256 FROM eventlog_files WHERE run_id = $1 AND name = $2 FOR UPDATE`, run, f.Name)
		switch err := row.Scan(&id, &cur, &curTotal, &curSize, &curSHA); {
		case errors.Is(err, pgx.ErrNoRows):
			var others int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM eventlog_files WHERE run_id = $1`, run).Scan(&others); err != nil {
				return err
			}
			if others > 0 {
				return errFile("file_refused", "A run hands back one file.")
			}
			used, err := usedFileBytes(ctx, tx)
			if err != nil {
				return err
			}
			if used+f.Size > limit {
				return apperr.Conflict("storage_full", "The space kept for exported files is full.")
			}
			err = tx.QueryRow(ctx, `INSERT INTO eventlog_files (run_id, organization_id, site_id, device_id, asker_id, name, status, total, size, sha256, expires_at)
				VALUES ($1, $2, $3, $4, $5, $6, 'uploading', $7, $8, $9, now() + make_interval(secs => $10)) RETURNING id`,
				run, org, site, device, asker, f.Name, f.Total, f.Size, f.SHA256, FileKeep.Seconds()).Scan(&id)
			if err != nil {
				return err
			}
			cur = FileUploading
		case err != nil:
			return err
		default:
			if curTotal != f.Total || curSize != f.Size || curSHA != f.SHA256 {
				return errFile("file_invalid", "The chunk does not match the file it says it belongs to.")
			}
		}
		if cur != FileUploading {
			return nil // a chunk sent again after the file was complete
		}
		if _, err := tx.Exec(ctx, `INSERT INTO eventlog_file_chunks (file_id, part, idx, data) VALUES ($1, 'staged', $2, $3)
			ON CONFLICT (file_id, part, idx) DO UPDATE SET data = excluded.data`, id, f.Index, data); err != nil {
			return err
		}
		var have int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM eventlog_file_chunks WHERE file_id = $1 AND part = 'staged'`, id).Scan(&have); err != nil {
			return err
		}
		if have < f.Total {
			return nil
		}
		return s.verifyStaged(ctx, tx, id, f)
	})
}

// verifyStaged reads the chunks of a complete upload in order and checks their
// total size and SHA-256 against what the agent said; the file is staged if
// they match, and refused, with its chunks gone, if not.
func (s *Service) verifyStaged(ctx context.Context, tx pgx.Tx, id uuid.UUID, f FileUpload) error {
	rows, err := tx.Query(ctx, `SELECT data FROM eventlog_file_chunks WHERE file_id = $1 AND part = 'staged' ORDER BY idx`, id)
	if err != nil {
		return err
	}
	h := sha256.New()
	var n int64
	for rows.Next() {
		var b []byte
		if err := rows.Scan(&b); err != nil {
			rows.Close()
			return err
		}
		n += int64(len(b))
		_, _ = h.Write(b)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	if n == f.Size && hex.EncodeToString(h.Sum(nil)) == f.SHA256 {
		_, err := tx.Exec(ctx, `UPDATE eventlog_files SET status = 'staged' WHERE id = $1`, id)
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM eventlog_file_chunks WHERE file_id = $1`, id); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE eventlog_files SET status = 'refused', reason = 'The file arrived changed: its size or SHA-256 differs from what the computer said.' WHERE id = $1`, id); err != nil {
		return err
	}
	return nil
}

// attachRunFiles keeps the files a result names and drops the others the run
// uploaded. A file must have arrived whole: staged, of the size and SHA-256 the
// result says. It returns why it did not, or "". An .evtx and a backup are kept
// as they came; a file of lines goes to the check.
func (s *Service) attachRunFiles(ctx context.Context, tx pgx.Tx, run uuid.UUID, files []eventrules.FileLine) (string, error) {
	names := []string{}
	for _, f := range files {
		names = append(names, f.Name)
		var id uuid.UUID
		err := tx.QueryRow(ctx, `UPDATE eventlog_files SET kind = $3, event_count = NULLIF($4, 0),
				status = CASE WHEN $3 = 'jsonl' THEN 'checking' ELSE 'ready' END,
				final_size = CASE WHEN $3 = 'jsonl' THEN NULL ELSE size END,
				final_sha256 = CASE WHEN $3 = 'jsonl' THEN NULL ELSE sha256 END,
				expires_at = now() + make_interval(secs => $7)
			WHERE run_id = $1 AND name = $2 AND status = 'staged' AND size = $5 AND sha256 = $6 RETURNING id`,
			run, f.Name, f.Kind, f.Count, f.Size, f.SHA256, FileKeep.Seconds()).Scan(&id)
		if errors.Is(err, pgx.ErrNoRows) {
			return "The computer's file did not arrive whole, so it is not kept.", nil
		}
		if err != nil {
			return "", err
		}
		if f.Kind == eventrules.FileJSONL {
			select {
			case s.fileWake <- struct{}{}:
			default:
			}
		}
	}
	_, err := tx.Exec(ctx, `DELETE FROM eventlog_files WHERE run_id = $1 AND name <> ALL($2)`, run, names)
	return "", err
}

// FileView is a file as the console shows it.
type FileView struct {
	ID        uuid.UUID `json:"id"`
	Kind      string    `json:"kind"`
	Name      string    `json:"name"`
	Status    string    `json:"status"`
	Reason    string    `json:"reason,omitempty"`
	Size      int64     `json:"size"`
	Events    int64     `json:"events,omitempty"`
	ExpiresAt time.Time `json:"expiresAt"`
}

// runFiles lists the files of a run for its result's view.
func (s *Service) runFiles(ctx context.Context, tx pgx.Tx, run uuid.UUID) ([]FileView, error) {
	rows, err := tx.Query(ctx, `SELECT id, coalesce(kind, ''), name, status, reason, coalesce(final_size, size), coalesce(event_count, 0), expires_at
		FROM eventlog_files WHERE run_id = $1 AND kind IS NOT NULL ORDER BY name`, run)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []FileView
	for rows.Next() {
		var v FileView
		if err := rows.Scan(&v.ID, &v.Kind, &v.Name, &v.Status, &v.Reason, &v.Size, &v.Events, &v.ExpiresAt); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

// chunkReader reads a file's staged chunks in order, each in a short
// transaction of its own.
type chunkReader struct {
	ctx   context.Context
	s     *Service
	id    uuid.UUID
	total int
	next  int
	buf   []byte
}

func (c *chunkReader) Read(p []byte) (int, error) {
	for len(c.buf) == 0 {
		if c.next >= c.total {
			return 0, io.EOF
		}
		err := c.s.db.ReadTx(c.ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(c.ctx, `SELECT data FROM eventlog_file_chunks WHERE file_id = $1 AND part = 'staged' AND idx = $2`, c.id, c.next).Scan(&c.buf)
		})
		if err != nil {
			return 0, err
		}
		c.next++
	}
	n := copy(p, c.buf)
	c.buf = c.buf[n:]
	return n, nil
}

// chunkWriter writes what it is given as 'final' chunks of 1 MiB, each in a
// short transaction of its own, and counts and hashes it.
type chunkWriter struct {
	ctx  context.Context
	s    *Service
	id   uuid.UUID
	buf  []byte
	idx  int
	size int64
	h    hash.Hash
}

func (w *chunkWriter) Write(p []byte) (int, error) {
	n := len(p)
	for len(p) > 0 {
		room := agentproto.FileChunk - len(w.buf)
		k := min(room, len(p))
		w.buf = append(w.buf, p[:k]...)
		p = p[k:]
		if len(w.buf) == agentproto.FileChunk {
			if err := w.flush(); err != nil {
				return 0, err
			}
		}
	}
	return n, nil
}

func (w *chunkWriter) flush() error {
	if len(w.buf) == 0 {
		return nil
	}
	err := w.s.db.InTx(w.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(w.ctx, `INSERT INTO eventlog_file_chunks (file_id, part, idx, data) VALUES ($1, 'final', $2, $3)`, w.id, w.idx, w.buf)
		return err
	})
	if err != nil {
		return err
	}
	w.idx++
	w.size += int64(len(w.buf))
	_, _ = w.h.Write(w.buf)
	w.buf = w.buf[:0]
	return nil
}

// CheckFiles checks the files of lines that wait for it, one at a time, until
// none is left. A server that stops midway leaves a claimed file, which the
// next claim takes again after staleCheck.
func (s *Service) CheckFiles(ctx context.Context) error {
	for ctx.Err() == nil {
		var id, run uuid.UUID
		var total int
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `UPDATE eventlog_files SET check_started_at = now() WHERE id = (
					SELECT id FROM eventlog_files WHERE status = 'checking'
					  AND (check_started_at IS NULL OR check_started_at < now() - make_interval(secs => $1))
					ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED) RETURNING id, run_id, total`, staleCheck.Seconds()).Scan(&id, &run, &total)
		})
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if err := s.checkFile(ctx, id, run, total); err != nil {
			s.log.Warn("jobs: checking an exported file failed; it will be tried again", "file", id, "error", err)
			return err
		}
	}
	return ctx.Err()
}

// refuseFile refuses a file: its chunks go and the run's file says why.
func (s *Service) refuseFile(ctx context.Context, id uuid.UUID, reason string, violations []string, run uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM eventlog_file_chunks WHERE file_id = $1`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE eventlog_files SET status = 'refused', reason = $2 WHERE id = $1`, id, reason); err != nil {
			return err
		}
		if len(violations) > 0 {
			return s.recordEventlogRefusedOnDevice(ctx, tx, run, violations)
		}
		return nil
	})
}

// checkFile reads a file of lines line by line with the rules a result is
// checked with, and writes what passes, compressed, as the file a download
// serves (ADR-0068, Export). It is bounded: at most 100,000 lines and
// 100,000 x 8 KiB decompressed, a line over 8 KiB refuses the file. No
// transaction is held while it decompresses or checks.
func (s *Service) checkFile(ctx context.Context, id, run uuid.UUID, total int) error {
	var raw []byte
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var kind *string
		return tx.QueryRow(ctx, `SELECT job_kind, job_input FROM easyrmm_job_run_input_system($1)`, run).Scan(&kind, &raw)
	})
	if err != nil {
		return err
	}
	in, err := eventrules.DecodeInput(raw)
	if err != nil {
		return s.refuseFile(ctx, id, "The request for this file cannot be read.", nil, run)
	}
	// The same rules as an export's page: its events, its time and its logs.
	chk := in
	chk.Op, chk.Format = eventrules.OpExport, ""
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM eventlog_file_chunks WHERE file_id = $1 AND part = 'final'`, id)
		return err
	}); err != nil {
		return err
	}
	gz, err := gzip.NewReader(&chunkReader{ctx: ctx, s: s, id: id, total: total})
	if err != nil {
		return s.refuseFile(ctx, id, "The file is not a valid gzip file.", nil, run)
	}
	cw := &chunkWriter{ctx: ctx, s: s, id: id, h: sha256.New()}
	out := gzip.NewWriter(cw)
	bound := &io.LimitedReader{R: gz, N: int64(eventrules.MaxFileEvents)*eventrules.ExportLineBytes + 1}
	sc := bufio.NewScanner(bound)
	sc.Buffer(make([]byte, 0, lineBufferStart), eventrules.ExportLineBytes+1)
	var lines, kept int64
	var batch []eventrules.Event
	now := s.now()
	violations := []string{}
	flushBatch := func() error {
		if len(batch) == 0 {
			return nil
		}
		res := &eventrules.Result{Begin: eventrules.Begin{V: eventrules.ResultVersion, Op: eventrules.OpExport, Clock: now.Format(time.RFC3339Nano)},
			Events: batch, End: &eventrules.End{}}
		v, err := eventrules.CheckResult(chk, res, now)
		if err != nil {
			return fmt.Errorf("%w: %s", errRefused, err.Error())
		}
		for _, x := range v.Violations {
			if !containsString(violations, x) {
				violations = append(violations, x)
			}
		}
		for i := range res.Events {
			b, err := marshalNoEscape(res.Events[i])
			if err != nil {
				return err
			}
			if _, err := out.Write(append(b, '\n')); err != nil {
				return err
			}
			kept++
		}
		batch = batch[:0]
		return nil
	}
	refuse := func(reason string) error { return s.refuseFile(ctx, id, reason, violations, run) }
	for sc.Scan() {
		lines++
		if lines > eventrules.MaxFileEvents {
			return refuse("The file holds more than 100,000 events.")
		}
		dec := json.NewDecoder(bytes.NewReader(sc.Bytes()))
		dec.DisallowUnknownFields()
		var e eventrules.Event
		if err := dec.Decode(&e); err != nil || e.T != eventrules.LineEvent {
			return refuse("A line of the file is not an event.")
		}
		batch = append(batch, e)
		if len(batch) == checkBatch {
			if err := flushBatch(); err != nil {
				if errors.Is(err, errRefused) {
					return refuse("The file did not match the request, so it is not kept: " + strings.TrimPrefix(err.Error(), errRefused.Error()+": ") + ".")
				}
				return err
			}
			if len(violations) > 0 {
				return refuse("The file broke a rule of EasyRMM, so it is not kept.")
			}
		}
	}
	if err := sc.Err(); err != nil {
		if errors.Is(err, bufio.ErrTooLong) {
			return refuse("A line of the file is over 8 KiB.")
		}
		return refuse("The file could not be read to the end.")
	}
	if bound.N <= 0 {
		return refuse("The file holds more than 100,000 events of 8 KiB.")
	}
	if err := flushBatch(); err != nil {
		if errors.Is(err, errRefused) {
			return refuse("The file did not match the request, so it is not kept: " + strings.TrimPrefix(err.Error(), errRefused.Error()+": ") + ".")
		}
		return err
	}
	if len(violations) > 0 {
		return refuse("The file broke a rule of EasyRMM, so it is not kept.")
	}
	if err := out.Close(); err != nil {
		return err
	}
	if err := cw.flush(); err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM eventlog_file_chunks WHERE file_id = $1 AND part = 'staged'`, id); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `UPDATE eventlog_files SET status = 'ready', final_size = $2, final_sha256 = $3, event_count = $4 WHERE id = $1`,
			id, cw.size, hex.EncodeToString(cw.h.Sum(nil)), kept)
		return err
	})
}

var errRefused = errors.New("refused")

func containsString(s []string, v string) bool {
	for _, x := range s {
		if x == v {
			return true
		}
	}
	return false
}

func marshalNoEscape(v any) ([]byte, error) {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimRight(b.Bytes(), "\n"), nil
}

// purgeFiles removes the files past their time and the uploads that never
// became a file, with their chunks.
func (s *Service) purgeFiles(ctx context.Context, tx pgx.Tx) (int64, error) {
	tag, err := tx.Exec(ctx, `DELETE FROM eventlog_files WHERE expires_at < now()`)
	if err != nil {
		return 0, err
	}
	n := tag.RowsAffected()
	tag, err = tx.Exec(ctx, `DELETE FROM job_run_files WHERE expires_at < now()`)
	if err != nil {
		return 0, err
	}
	return n + tag.RowsAffected(), nil
}

// recordFileDownload writes eventlog.export for a download, before the first
// byte, in its own short transaction (ADR-0066's rule for downloads).
func (s *Service) recordFileDownload(ctx context.Context, actor audit.Actor, org, site, device uuid.UUID, details map[string]any) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return s.audit.Write(ctx, tx, audit.Event{Actor: actor, Action: "eventlog.export", Outcome: audit.Success,
			OrganizationID: org, SiteID: site, DeviceID: device, TargetType: "device", TargetID: device.String(), Details: details})
	})
}
