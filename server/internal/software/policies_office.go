package software

import (
	"context"
	"encoding/json"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/office"
)

// Office in policies (ADR-0105 D9). A policy that uses an Office entry runs
// the Office software job with the entry's saved choice, unattended: the
// choice cannot close apps or remove other Office versions, and the job is
// made with the same rule so that a hand-edited row cannot get past it.

// StatusBlocked: the last unattended run on the device was refused by the
// device's own pre-check (exit 2) or is still installing in the background
// (exit 5). It is not retried until the device reports something new, or the
// operator applies the policy again from the console after fixing the cause.
const StatusBlocked = "blocked"

// Exit codes of the Office script a policy treats as "blocked" (ADR-0105 3.3).
const (
	officeExitRefused    = 2
	officeExitInBackdrop = 5
)

// officeActions maps a policy's action to the Office job's action.
var officeActions = map[string]office.Action{
	ActionInstall: office.ActionInstall,
	ActionRemove:  office.ActionUninstall,
	ActionUpdate:  office.ActionUpdate,
}

// officeInventoryNames are the names a device's program list shows for an
// Office product: the product's own name, except that the subscription Visio
// and Project are listed as "Microsoft Visio" and "Microsoft Project".
func officeInventoryNames(products []string) []string {
	var out []string
	for _, id := range products {
		p, ok := office.ProductByID(id)
		if !ok {
			continue
		}
		name := p.Name
		switch id {
		case "VisioProRetail":
			name = "Microsoft Visio -"
		case "ProjectProRetail":
			name = "Microsoft Project -"
		}
		out = append(out, strings.ToLower(name))
	}
	return out
}

// EvaluateOffice decides what an Office policy asks of one device, given how
// many of the entry's products the device reports (present of total). An
// install is done when every product is there, a removal when none is, and an
// update needs at least one installed (it runs, and Office decides).
func EvaluateOffice(action string, req office.Request, present, total int) Decision {
	oa, ok := officeActions[action]
	if !ok {
		return Decision{Status: StatusCompliant}
	}
	run := func(st string) Decision {
		cp := req
		cp.Products = append([]string(nil), req.Products...)
		cp.Languages = append([]string(nil), req.Languages...)
		cp.ExcludeApps = append([]string(nil), req.ExcludeApps...)
		return Decision{Action: &jobs.Software{Action: string(oa), Manager: jobs.ManagerOffice, Office: &cp}, Status: st}
	}
	switch oa {
	case office.ActionInstall:
		if present >= total && total > 0 {
			return Decision{Status: StatusCompliant}
		}
		return run(StatusPending)
	case office.ActionUninstall:
		if present == 0 {
			return Decision{Status: StatusCompliant}
		}
		return run(StatusPending)
	default:
		if present == 0 {
			return Decision{Status: StatusCompliant}
		}
		return run(StatusUnknown)
	}
}

// officePresent counts, per device, how many of the entry's products its
// program list shows.
func officePresent(ctx context.Context, tx pgx.Tx, ids []uuid.UUID, req office.Request) (map[uuid.UUID]int, int, error) {
	names := officeInventoryNames(req.Products)
	out := map[uuid.UUID]int{}
	if len(ids) == 0 || len(names) == 0 {
		return out, len(names), nil
	}
	rows, err := tx.Query(ctx, `SELECT s.device_id, count(DISTINCT n) FROM device_software s, unnest($2::text[]) n
		WHERE s.device_id = ANY ($1) AND position(n in lower(s.name)) > 0 GROUP BY s.device_id`, ids, names)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var n int
		if err := rows.Scan(&id, &n); err != nil {
			return nil, 0, err
		}
		out[id] = n
	}
	return out, len(names), rows.Err()
}

// officeBlocked returns the devices whose latest finished run of this entry's
// Office job was refused (exit 2) or still installing (exit 5) and that have
// not reported inventory since. The run's output is not readable here, so the
// reason is the script's documented meaning of the exit code.
func officeBlocked(ctx context.Context, tx pgx.Tx, ids []uuid.UUID, entry uuid.UUID) (map[uuid.UUID]string, error) {
	out := map[uuid.UUID]string{}
	if len(ids) == 0 {
		return out, nil
	}
	rows, err := tx.Query(ctx, `SELECT DISTINCT ON (r.device_id) r.device_id, r.exit_code,
			r.finished_at < coalesce(i.received_at, '-infinity'::timestamptz)
		FROM job_runs r JOIN jobs j ON j.id = r.job_id LEFT JOIN device_inventory i ON i.device_id = r.device_id
		WHERE r.device_id = ANY ($1) AND r.finished_at IS NOT NULL AND j.kind = 'software'
			AND j.software->>'manager' = 'office' AND j.software->'office'->'activation'->>'savedFrom' = $2
		ORDER BY r.device_id, r.finished_at DESC`, ids, entry.String())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var code *int
		var inventoryNewer bool
		if err := rows.Scan(&id, &code, &inventoryNewer); err != nil {
			return nil, err
		}
		if code == nil || inventoryNewer {
			continue
		}
		switch *code {
		case officeExitRefused:
			out[id] = "Blocked: the computer's own check refused the install (see the job's output). It is not retried until the computer reports new inventory or you run it as a one-off job from the Software page."
		case officeExitInBackdrop:
			out[id] = "Blocked: Office is still installing in the background. It is not retried until the computer reports new inventory or you run it as a one-off job from the Software page."
		}
	}
	return out, rows.Err()
}

// groupKey identifies jobs that can share one software job: the action, and
// for Office the content of the choice (Software.Office is a pointer, so two
// equal choices are never equal as map keys).
type groupKey struct {
	sw     jobs.Software
	office string
}

func keyOf(sw jobs.Software) groupKey {
	k := groupKey{sw: sw}
	if sw.Office != nil {
		b, _ := json.Marshal(sw.Office)
		k.office, k.sw.Office = string(b), nil
	}
	return k
}
