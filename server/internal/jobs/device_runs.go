package jobs

import (
	"context"
	"encoding/base64"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Page sizes of a device's script runs.
const (
	DefaultDeviceRunsPage = 25
	MaxDeviceRunsPage     = 100
)

// DeviceRun is one script run on a device, for the Scripts page: the run,
// who started its job, and, to those who may read output, how much it has.
// What the run printed is never in it: the page reads that when a run is
// opened (ReadOutput, with its audit record).
type DeviceRun struct {
	*Run
	StartedBy string `json:"startedBy"`
}

// DeviceRunsPage is a page of a device's script runs, newest first.
type DeviceRunsPage struct {
	Items []*DeviceRun `json:"items"`
	// NextCursor asks for the page after this one; empty on the last.
	NextCursor string `json:"nextCursor"`
}

// ListDeviceScriptRuns returns a page of the script runs on a device that
// the caller may see, newest first. cursor is the previous page's
// NextCursor, empty for the first page. Output sizes come with a run only
// where the caller holds job.view_sensitive, as in GetRun.
func (s *Service) ListDeviceScriptRuns(ctx context.Context, c access.Caller, device uuid.UUID, cursor string, limit int) (*DeviceRunsPage, error) {
	if limit <= 0 {
		limit = DefaultDeviceRunsPage
	}
	limit = min(limit, MaxDeviceRunsPage)
	at, id, err := parseRunCursor(cursor)
	if err != nil {
		return nil, err
	}
	page := &DeviceRunsPage{Items: []*DeviceRun{}}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+runColumns+`, j.created_by_label, r.stdout_bytes, r.stderr_bytes, r.output_removed_at`+runFrom+`
			WHERE r.device_id = $1 AND j.kind = $2 AND NOT j.hidden
			  AND ($3::timestamptz IS NULL OR (r.created_at, r.id) < ($3, $4::uuid))
			ORDER BY r.created_at DESC, r.id DESC LIMIT $5`,
			device, KindScript, at, id, limit+1)
		if err != nil {
			return err
		}
		defer rows.Close()
		var n int
		var last *Run
		for rows.Next() {
			var by string
			state := &OutputState{}
			r, err := scanRun(rows, &by, &state.StdoutBytes, &state.StderrBytes, &state.OutputRemovedAt)
			if err != nil {
				return err
			}
			if n++; n > limit {
				// One more than a page: there is a next one.
				page.NextCursor = runCursor(last)
				break
			}
			last = r
			site := rbac.Site(r.OrganizationID, r.SiteID)
			if !c.Can(rbac.PermJobView, site) {
				continue
			}
			s.decorateRun(c, r)
			r.RunDetail = &RunDetail{CanViewOutput: c.Can(rbac.PermJobViewSensitive, site), CanRemoveOutput: c.Can(rbac.PermJobViewSensitive, site) && c.Can(rbac.PermJobManage, site)}
			if r.CanViewOutput {
				r.OutputState = state
			}
			page.Items = append(page.Items, &DeviceRun{Run: r, StartedBy: by})
		}
		return rows.Err()
	})
	return page, err
}

// runCursor names the place after r in the order of the list: where r was
// created and its id.
func runCursor(r *Run) string {
	return base64.RawURLEncoding.EncodeToString([]byte(r.CreatedAt.UTC().Format(time.RFC3339Nano) + "|" + r.ID.String()))
}

// parseRunCursor reads a cursor; empty gives the start of the list.
func parseRunCursor(cursor string) (*time.Time, *uuid.UUID, error) {
	if cursor == "" {
		return nil, nil, nil
	}
	bad := apperr.Invalid("cursor", "That page is not valid any more. Go back to the first page.")
	raw, err := base64.RawURLEncoding.DecodeString(cursor)
	if err != nil {
		return nil, nil, bad
	}
	ts, idText, ok := strings.Cut(string(raw), "|")
	if !ok {
		return nil, nil, bad
	}
	at, err := time.Parse(time.RFC3339Nano, ts)
	if err != nil {
		return nil, nil, bad
	}
	id, err := uuid.Parse(idText)
	if err != nil {
		return nil, nil, bad
	}
	return &at, &id, nil
}
