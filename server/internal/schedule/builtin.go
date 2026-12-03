package schedule

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

// MissingScript is why a run fails once its task's script is gone from the
// library. Nothing in the database ties a task to its script's row, so a
// task outlives the script it names, and says so here.
const MissingScript = "The script this task ran no longer exists: it was deleted, or it was a built-in script that this version of EasyRMM no longer has. Choose another script for the task and save it."

// BuiltinTextChanged moves the pin of every scheduled task that runs the
// built-in script and was in step with its old text to the new text, and
// names those tasks (jobs.BuiltinFollower). The sync of the built-in
// scripts calls it in the transaction that writes the new text.
//
// A task pins its script's hash so that a changed script does not run
// unread. A built-in script's text is reviewed and released with EasyRMM,
// and upgrading is the administrator's decision to take it; a check that
// silently stops running after an upgrade is the worse failure. A task whose
// pin already differed from the old text was out of step before the upgrade,
// through something other than it, and stays flagged. Canceled and completed
// tasks will not run again and are left as they are.
func (s *Service) BuiltinTextChanged(ctx context.Context, tx pgx.Tx, script uuid.UUID, oldSHA256, newSHA256 string) ([]string, error) {
	return taskNames(tx.Query(ctx, `UPDATE automations a SET script_sha256 = $3 FROM organizations o
		WHERE o.id = a.organization_id AND a.step_kind = 'script' AND a.script_id = $1 AND a.script_sha256 = $2
		  AND a.state IN ('active', 'paused')
		RETURNING a.name, o.name`, script, oldSHA256, newSHA256))
}

// BuiltinRemoved names the scheduled tasks that still run a built-in script
// the sync is about to remove (jobs.BuiltinFollower). They are left as they
// are: their next run fails with MissingScript, and the console shows it on
// the task. Canceled and completed tasks will not run again and are left out.
func (s *Service) BuiltinRemoved(ctx context.Context, tx pgx.Tx, script uuid.UUID) ([]string, error) {
	return taskNames(tx.Query(ctx, `SELECT a.name, o.name FROM automations a JOIN organizations o ON o.id = a.organization_id
		WHERE a.step_kind = 'script' AND a.script_id = $1 AND a.state IN ('active', 'paused')`, script))
}

// taskNames reads tasks as "name (organization)", which is what tells two
// organizations' tasks of one name apart in a record of the whole platform.
func taskNames(rows pgx.Rows, err error) ([]string, error) {
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var task, org string
		if err := rows.Scan(&task, &org); err != nil {
			return nil, err
		}
		out = append(out, task+" ("+org+")")
	}
	return out, rows.Err()
}
