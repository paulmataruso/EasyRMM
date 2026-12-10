package cabackups

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

// The server raises these alerts itself, on the CA's computer, with no policy. There is one open alert per computer, kind and
// subject (the unique index of migration 99980). A subject is a backup's or a restore's ID, or the computer's for
// "overdue". An alert names the CA and says what happened; it never holds a path, a serial or a password, since everyone who
// sees the computer sees its alerts.

const alertConflict = `ON CONFLICT (device_id, kind, subject) WHERE kind IN ('ca_backup_failed', 'ca_backup_overdue', 'ca_backup_key_download', 'ca_backup_password_shown') AND status <> 'resolved'`

// raiseAlert opens an alert, or refreshes the open one of the same kind and subject.
func raiseAlert(ctx context.Context, tx pgx.Tx, device uuid.UUID, kind, name, subject, label, severity, detail string) error {
	_, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
		VALUES (NULL, $1, $2, $3, NULL, 0, $4, $5, $6, left($7, 500), 0, 0, now())
		`+alertConflict+` DO UPDATE SET detail = excluded.detail, severity = excluded.severity`,
		device, name, kind, severity, subject, truncate(label, 200), detail)
	return err
}

// resolveAlert closes the open alerts of a kind and subject on a computer.
func resolveAlert(ctx context.Context, tx pgx.Tx, device uuid.UUID, kind, subject string) error {
	_, err := tx.Exec(ctx, `UPDATE alerts SET status = 'resolved', resolved_at = now(), resolution = 'cleared'
		WHERE device_id = $1 AND kind = $2 AND subject = $3 AND status <> 'resolved'`, device, kind, subject)
	return err
}
