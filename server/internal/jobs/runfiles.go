package jobs

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Files a script run hands back, and large inputs it is given (WP-M2).
//
// A winmod run writes files in its files folder (EASYRMM_JOB_FILES); after the
// script has ended with success the agent sends each in signed chunks, as for
// the event log's files (eventlog_files.go), and the server checks the whole
// against the size and SHA-256 the agent said. The code that asked for the run
// (the CA backup service) reads the files through RunFiles and OpenRunFile.
// No route serves them to a console user, and no byte of them is logged.
//
// An input goes the other way: the server stores it for the job before the
// run is delivered (StoreJobInput), the signed job names it (JobInputs), and
// the agent fetches it chunk by chunk for its own run only (InputChunk).
// Chunks are a megabyte each, so a file of 64 MiB moves in 64 short requests,
// each retried alone, and the whole is checked at both ends.

// Limits.
const (
	// RunFileKeep is how long a file a run handed back is kept unless its
	// reader deletes it sooner; InputKeep is the same for an input.
	RunFileKeep = 24 * time.Hour
	InputKeep   = 6 * time.Hour
	// MaxRunOutputFiles is how many files one run hands back.
	MaxRunOutputFiles = 8
)

// RunFile is a file a run handed back.
type RunFile struct {
	Name   string
	Size   int64
	SHA256 string
	// Ready is false while chunks are still arriving; Reason says why a file
	// was refused.
	Ready  bool
	Reason string
}

// usedFileBytes is what every kept file takes, event log files and these.
func usedFileBytes(ctx context.Context, tx pgx.Tx) (int64, error) {
	var used int64
	err := tx.QueryRow(ctx, `SELECT
		(SELECT coalesce(sum(size), 0) FROM eventlog_files WHERE status <> 'refused') +
		(SELECT coalesce(sum(size), 0) FROM job_run_files WHERE status <> 'refused')`).Scan(&used)
	return used, err
}

// stageScriptFile keeps one chunk of a file a winmod run hands back. The run's
// row is locked by the caller. The first chunk makes the file's row after the
// checks that bound storage; the last chunk checks the whole.
func (s *Service) stageScriptFile(ctx context.Context, tx pgx.Tx, limit int64, device, run uuid.UUID, f FileUpload, data []byte) error {
	var job, org, site uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT job_id, organization_id, site_id FROM job_runs WHERE id = $1`, run).Scan(&job, &org, &site); err != nil {
		return err
	}
	var id uuid.UUID
	var cur string
	var curTotal int
	var curSize int64
	var curSHA string
	err := tx.QueryRow(ctx, `SELECT id, status, total, size, sha256 FROM job_run_files WHERE job_id = $1 AND direction = 'out' AND name = $2 FOR UPDATE`,
		job, f.Name).Scan(&id, &cur, &curTotal, &curSize, &curSHA)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		var others int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM job_run_files WHERE run_id = $1`, run).Scan(&others); err != nil {
			return err
		}
		if others >= MaxRunOutputFiles {
			return errFile("file_refused", "A run hands back a few files, and this one is one too many.")
		}
		used, err := usedFileBytes(ctx, tx)
		if err != nil {
			return err
		}
		if used+f.Size > limit {
			return apperr.Conflict("storage_full", "The space kept for files is full.")
		}
		if err := tx.QueryRow(ctx, `INSERT INTO job_run_files (direction, job_id, run_id, organization_id, site_id, device_id, name, status, total, size, sha256, expires_at)
			VALUES ('out', $1, $2, $3, $4, $5, $6, 'uploading', $7, $8, $9, now() + make_interval(secs => $10)) RETURNING id`,
			job, run, org, site, device, f.Name, f.Total, f.Size, f.SHA256, RunFileKeep.Seconds()).Scan(&id); err != nil {
			return err
		}
		cur = "uploading"
	case err != nil:
		return err
	default:
		if curTotal != f.Total || curSize != f.Size || curSHA != f.SHA256 {
			return errFile("file_invalid", "The chunk does not match the file it says it belongs to.")
		}
	}
	if cur != "uploading" {
		return nil // a chunk sent again after the file was complete
	}
	if _, err := tx.Exec(ctx, `INSERT INTO job_run_file_chunks (file_id, idx, data) VALUES ($1, $2, $3)
		ON CONFLICT (file_id, idx) DO UPDATE SET data = excluded.data`, id, f.Index, data); err != nil {
		return err
	}
	var have int
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM job_run_file_chunks WHERE file_id = $1`, id).Scan(&have); err != nil {
		return err
	}
	if have < f.Total {
		return nil
	}
	n, sum, err := hashChunks(ctx, tx, id)
	if err != nil {
		return err
	}
	if n == f.Size && sum == f.SHA256 {
		_, err := tx.Exec(ctx, `UPDATE job_run_files SET status = 'ready' WHERE id = $1`, id)
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM job_run_file_chunks WHERE file_id = $1`, id); err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `UPDATE job_run_files SET status = 'refused', reason = 'The file arrived changed: its size or SHA-256 differs from what the computer said.' WHERE id = $1`, id)
	return err
}

// hashChunks reads a file's chunks in order and returns their total size and
// SHA-256.
func hashChunks(ctx context.Context, tx pgx.Tx, id uuid.UUID) (int64, string, error) {
	rows, err := tx.Query(ctx, `SELECT data FROM job_run_file_chunks WHERE file_id = $1 ORDER BY idx`, id)
	if err != nil {
		return 0, "", err
	}
	defer rows.Close()
	h := sha256.New()
	var n int64
	for rows.Next() {
		var b []byte
		if err := rows.Scan(&b); err != nil {
			return 0, "", err
		}
		n += int64(len(b))
		_, _ = h.Write(b)
	}
	if err := rows.Err(); err != nil {
		return 0, "", err
	}
	return n, hex.EncodeToString(h.Sum(nil)), nil
}

// RunFiles lists the files a run handed back, ready or not.
func (s *Service) RunFiles(ctx context.Context, run uuid.UUID) ([]RunFile, error) {
	var out []RunFile
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT name, size, sha256, status = 'ready', reason FROM job_run_files
			WHERE run_id = $1 AND direction = 'out' ORDER BY name`, run)
		if err != nil {
			return err
		}
		defer rows.Close()
		out = nil
		for rows.Next() {
			var f RunFile
			if err := rows.Scan(&f.Name, &f.Size, &f.SHA256, &f.Ready, &f.Reason); err != nil {
				return err
			}
			out = append(out, f)
		}
		return rows.Err()
	})
	return out, err
}

// OpenRunFile opens a ready file a run handed back. Every chunk is read in a
// short transaction of its own, so a large file holds no connection. The
// caller checks the bytes against the file's SHA-256 if it needs to.
func (s *Service) OpenRunFile(ctx context.Context, run uuid.UUID, name string) (io.ReadCloser, RunFile, error) {
	var f RunFile
	var id uuid.UUID
	var total int
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, total, size, sha256, reason FROM job_run_files
			WHERE run_id = $1 AND direction = 'out' AND name = $2 AND status = 'ready'`, run, name).Scan(&id, &total, &f.Size, &f.SHA256, &f.Reason)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, RunFile{}, apperr.NotFound()
	}
	if err != nil {
		return nil, RunFile{}, err
	}
	f.Name, f.Ready = name, true
	return &runFileReader{ctx: ctx, s: s, id: id, total: total}, f, nil
}

type runFileReader struct {
	ctx   context.Context
	s     *Service
	id    uuid.UUID
	total int
	next  int
	buf   []byte
}

func (r *runFileReader) Read(p []byte) (int, error) {
	for len(r.buf) == 0 {
		if r.next >= r.total {
			return 0, io.EOF
		}
		b, err := r.s.chunk(r.ctx, r.id, r.next)
		if err != nil {
			return 0, err
		}
		r.buf, r.next = b, r.next+1
	}
	n := copy(p, r.buf)
	r.buf = r.buf[n:]
	return n, nil
}

func (r *runFileReader) Close() error { r.buf = nil; return nil }

func (s *Service) chunk(ctx context.Context, file uuid.UUID, idx int) ([]byte, error) {
	var b []byte
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT data FROM job_run_file_chunks WHERE file_id = $1 AND idx = $2`, file, idx).Scan(&b)
	})
	return b, err
}

// DeleteRunFiles deletes the files a run handed back, with their chunks. The
// code that took them calls it as soon as it has them.
func (s *Service) DeleteRunFiles(ctx context.Context, run uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM job_run_files WHERE run_id = $1 AND direction = 'out'`, run)
		return err
	})
}

// inputScope runs one statement on the input tables with the system scope, which is all their row level security lets
// through, and puts the scope back at once. It is a savepoint, so the setting cannot outlast it: when the statement
// fails the savepoint is rolled back, which restores the scope too. Nothing but the statement runs raised.
func inputScope(ctx context.Context, tx pgx.Tx, fn func(tx pgx.Tx) error) error {
	var prev string
	if err := tx.QueryRow(ctx, `SELECT coalesce(current_setting('easyrmm.scope_all', true), '')`).Scan(&prev); err != nil {
		return err
	}
	sp, err := tx.Begin(ctx)
	if err != nil {
		return err
	}
	if _, err := sp.Exec(ctx, `SELECT set_config('easyrmm.scope_all', 'on', true)`); err != nil {
		_ = sp.Rollback(ctx)
		return err
	}
	if err := fn(sp); err != nil {
		_ = sp.Rollback(ctx)
		return err
	}
	if err := sp.Commit(ctx); err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `SELECT set_config('easyrmm.scope_all', $1, true)`, prev)
	return err
}

// JobInputOwner says whose job an input is stored for.
type JobInputOwner struct {
	Job, Organization, Site, Device uuid.UUID
	// Keep is how long the input is kept; zero means InputKeep. A job that may
	// wait days for an offline computer sets it to the job's own wait.
	Keep time.Duration
}

// StoreJobInput stores a large input for a job, in the transaction that makes
// the job (so no run is delivered without it), and returns what the signed job
// names. It reads r to its end and refuses one above agentproto.MaxFileUploadBytes
// or empty, a name the agent would not accept, or a full store.
func (s *Service) StoreJobInput(ctx context.Context, tx pgx.Tx, o JobInputOwner, name string, r io.Reader) (agentproto.JobInput, error) {
	if !agentproto.ValidFileName(name) {
		return agentproto.JobInput{}, apperr.Invalid("name", "The input's name is not one the computer accepts.")
	}
	limit, err := s.FilesLimit(ctx)
	if err != nil {
		return agentproto.JobInput{}, err
	}
	var used int64
	if err := inputScope(ctx, tx, func(tx pgx.Tx) (err error) { used, err = usedFileBytes(ctx, tx); return err }); err != nil {
		return agentproto.JobInput{}, err
	}
	keep := o.Keep
	if keep <= 0 {
		keep = InputKeep
	}
	var id uuid.UUID
	// The row is inserted with placeholders for what only the whole shows, and
	// completed after the last chunk.
	if err := inputScope(ctx, tx, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `INSERT INTO job_run_files (direction, job_id, organization_id, site_id, device_id, name, status, total, size, sha256, expires_at)
		VALUES ('in', $1, $2, $3, $4, $5, 'uploading', 1, 1, repeat('0', 64), now() + make_interval(secs => $6)) RETURNING id`,
			o.Job, o.Organization, o.Site, o.Device, name, keep.Seconds()).Scan(&id)
	}); err != nil {
		return agentproto.JobInput{}, fmt.Errorf("jobs: storing an input: %w", err)
	}
	h := sha256.New()
	buf := make([]byte, agentproto.FileChunk)
	var size int64
	idx := 0
	for {
		n, rerr := io.ReadFull(r, buf)
		if n > 0 {
			size += int64(n)
			if size > agentproto.MaxFileUploadBytes {
				return agentproto.JobInput{}, apperr.Invalid("input", "The input is larger than 64 MiB.")
			}
			if used+size > limit {
				return agentproto.JobInput{}, apperr.Conflict("storage_full", "The space kept for files is full.")
			}
			_, _ = h.Write(buf[:n])
			if err := inputScope(ctx, tx, func(tx pgx.Tx) error {
				_, err := tx.Exec(ctx, `INSERT INTO job_run_file_chunks (file_id, idx, data) VALUES ($1, $2, $3)`, id, idx, buf[:n])
				return err
			}); err != nil {
				return agentproto.JobInput{}, err
			}
			idx++
		}
		if rerr != nil {
			if errors.Is(rerr, io.EOF) || errors.Is(rerr, io.ErrUnexpectedEOF) {
				break
			}
			return agentproto.JobInput{}, rerr
		}
	}
	if size == 0 {
		return agentproto.JobInput{}, apperr.Invalid("input", "The input is empty.")
	}
	sum := hex.EncodeToString(h.Sum(nil))
	if err := inputScope(ctx, tx, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE job_run_files SET status = 'ready', total = $2, size = $3, sha256 = $4 WHERE id = $1`, id, idx, size, sum)
		return err
	}); err != nil {
		return agentproto.JobInput{}, err
	}
	return agentproto.JobInput{Name: name, SHA256: sum, Size: size}, nil
}

// JobInputs lists the inputs stored for a job, for the signed job to name.
func (s *Service) JobInputs(ctx context.Context, tx pgx.Tx, job uuid.UUID) ([]agentproto.JobInput, error) {
	rows, err := tx.Query(ctx, `SELECT name, sha256, size FROM job_run_files WHERE job_id = $1 AND direction = 'in' AND status = 'ready' ORDER BY name`, job)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []agentproto.JobInput
	for rows.Next() {
		var in agentproto.JobInput
		if err := rows.Scan(&in.Name, &in.SHA256, &in.Size); err != nil {
			return nil, err
		}
		out = append(out, in)
	}
	return out, rows.Err()
}

// DeleteJobInputs deletes the inputs of a job once it has settled.
func (s *Service) DeleteJobInputs(ctx context.Context, job uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM job_run_files WHERE job_id = $1 AND direction = 'in'`, job)
		return err
	})
}

// DeleteDeviceInputs deletes the inputs of a job that were stored for one
// device, once its run has settled: the other devices' runs still need theirs.
func (s *Service) DeleteDeviceInputs(ctx context.Context, job, device uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM job_run_files WHERE job_id = $1 AND device_id = $2 AND direction = 'in'`, job, device)
		return err
	})
}

// InputChunk is chunk idx of an input of the run's own job, for the run's own
// device while the run is open. Any other request is a run that is not found:
// an agent learns nothing of inputs that are not its own.
func (s *Service) InputChunk(ctx context.Context, device, run uuid.UUID, name string, idx int) ([]byte, error) {
	if !agentproto.ValidFileName(name) || idx < 0 {
		return nil, ErrRunNotFound
	}
	var file uuid.UUID
	var total int
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT f.id, f.total FROM job_runs r JOIN job_run_files f ON f.job_id = r.job_id
			WHERE r.id = $1 AND r.device_id = $2 AND r.status IN ('sent', 'running')
			  AND f.direction = 'in' AND f.name = $3 AND f.status = 'ready' AND f.device_id = r.device_id AND f.expires_at > now()`,
			run, device, name).Scan(&file, &total)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrRunNotFound
	}
	if err != nil {
		return nil, err
	}
	if idx >= total {
		return nil, errFile("file_invalid", "The input has no such chunk.")
	}
	b, err := s.chunk(ctx, file, idx)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrRunNotFound
	}
	return b, err
}

// isWinmodKind says a job's kind is winmod, the only script kind that hands
// files back.
func isWinmodKind(kind *string) bool { return kind != nil && strings.EqualFold(*kind, KindWinmod) }
