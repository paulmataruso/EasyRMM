package jobs

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// LiveOutput is what a running script has printed lately (ADR-0064): the
// tail of its combined output, where that output ends, and whether the run
// is still running. When it is not, the page reads the run's output instead.
type LiveOutput struct {
	Position int64  `json:"position"`
	Tail     string `json:"tail"`
	Running  bool   `json:"running"`
}

// PostLiveOutput keeps the tail an agent sent for its running run. It writes
// only while the run is running (the run's row is locked against Result,
// which deletes the live row), and never moves the position back, so a late
// post cannot undo a newer one or outlive the result.
func (s *Service) PostLiveOutput(ctx context.Context, device, run uuid.UUID, in agentproto.LiveOutputRequest) error {
	if in.Position < 0 {
		return ErrBadResult
	}
	tail := cleanText(in.Tail, true)
	if len(tail) > agentproto.LiveTail*2 {
		tail = tail[len(tail)-agentproto.LiveTail*2:]
		for len(tail) > 0 && tail[0]&0xC0 == 0x80 {
			tail = tail[1:]
		}
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var status string
		err := tx.QueryRow(ctx, `SELECT status FROM job_runs WHERE id = $1 AND device_id = $2 FOR SHARE`, run, device).Scan(&status)
		if errors.Is(err, pgx.ErrNoRows) {
			return ErrRunNotFound
		}
		if err != nil || status != StatusRunning {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO live_output (run_id, tail, position) VALUES ($1, $2, $3)
			ON CONFLICT (run_id) DO UPDATE SET tail = EXCLUDED.tail, position = EXCLUDED.position, updated_at = now()
			WHERE EXCLUDED.position >= live_output.position`, run, tail, in.Position)
		return err
	})
}

// ReadLiveOutput returns a run's live tail to a caller who holds
// job.view_sensitive at its site; a run that is not running answers
// running false with nothing.
func (s *Service) ReadLiveOutput(ctx context.Context, c access.Caller, id uuid.UUID) (*LiveOutput, error) {
	out := &LiveOutput{}
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var org, site uuid.UUID
		var status string
		err := tx.QueryRow(ctx, `SELECT organization_id, site_id, status FROM job_runs WHERE id = $1`, id).Scan(&org, &site, &status)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		at := rbac.Site(org, site)
		switch {
		case !c.Can(rbac.PermJobView, at):
			return apperr.NotFound()
		case !c.Can(rbac.PermJobViewSensitive, at):
			return apperr.Forbidden()
		}
		out.Running = status == StatusRunning
		if !out.Running {
			return nil
		}
		err = tx.QueryRow(ctx, `SELECT tail, position FROM live_output WHERE run_id = $1`, id).Scan(&out.Tail, &out.Position)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}
