package serverenv

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Notices is where the recorder raises what an operator must see: platform
// notices (notify.Service has these two methods), one open per kind and
// subject.
type Notices interface {
	RaisePlatformNotice(ctx context.Context, kind, subject, title, detail string) error
	ResolvePlatformNotice(ctx context.Context, kind, subject string) error
}

// Notice kinds raised here (ADR-0061, "Recorded per server").
const (
	NoticeSharedID    = "server_id_shared"
	NoticeNoRecord    = "server_no_record"
	NoticeRecordWrite = "server_record_failed"
)

// Intervals and limits of the checks.
const (
	// CheckEvery is the wait between two checks for a shared ID.
	CheckEvery = time.Minute
	// LiveWithin is how recent a process's row must be for it to count as live.
	LiveWithin = 2 * time.Minute
	// SeenWithin is how far back the no-record notice looks for computers.
	SeenWithin = 30 * 24 * time.Hour
	// MaxNamed is how many computers the no-record notice names.
	MaxNamed = 10
)

// markInstance writes this server's ID on this process's row in
// server_instances (InstanceID). Without InstanceID it does nothing, and the
// recorder never sees a shared ID.
func (r *Recorder) markInstance(ctx context.Context) error {
	if r.InstanceID == "" {
		return nil
	}
	return r.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE server_instances SET server_id = $1 WHERE id = $2 AND server_id IS DISTINCT FROM $1`, r.ID, r.InstanceID)
		return err
	})
}

// SharedIDs lists the server IDs that two live processes name. A row is live
// when seen in the last LiveWithin, and a pair counts only when both rows were
// refreshed after the later of the two started, so that a restarted server's
// last row never counts against its new one.
func SharedIDs(ctx context.Context, db *database.DB) ([]string, error) {
	var ids []string
	err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT DISTINCT a.server_id FROM server_instances a
			JOIN server_instances b ON b.server_id = a.server_id AND b.id > a.id
			WHERE a.seen_at > now() - make_interval(secs => $1) AND b.seen_at > now() - make_interval(secs => $1)
			  AND a.seen_at > greatest(a.started_at, b.started_at) AND b.seen_at > greatest(a.started_at, b.started_at)
			ORDER BY 1`, LiveWithin.Seconds())
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				return err
			}
			ids = append(ids, id)
		}
		return rows.Err()
	})
	return ids, err
}

// CheckShared raises a notice when another live process names this server's
// ID, a data directory that was cloned, and resolves it when none does.
func (r *Recorder) CheckShared(ctx context.Context) error {
	if r.Notices == nil {
		return nil
	}
	if err := r.markInstance(ctx); err != nil {
		return err
	}
	ids, err := SharedIDs(ctx, r.DB)
	if err != nil {
		return err
	}
	for _, id := range ids {
		if id == r.ID {
			return r.Notices.RaisePlatformNotice(ctx, NoticeSharedID, r.ID, "Two servers share one server ID",
				"Two running servers name the ID "+r.ID+": a data directory was copied. Delete the file "+FileName+" in the copy's data directory and restart that server.")
		}
	}
	return r.Notices.ResolvePlatformNotice(ctx, NoticeSharedID, r.ID)
}

// FirstRecord reports whether this is a start with no record: no row for this
// server and none for any other, on a database an earlier version has run on
// (it has users; a new install has none until its first sign-up).
func (r *Recorder) FirstRecord(ctx context.Context) (noRecord bool, err error) {
	err = r.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT NOT EXISTS (SELECT 1 FROM server_env_pairs) AND EXISTS (SELECT 1 FROM users)`).Scan(&noRecord)
	})
	return noRecord, err
}

// RaiseNoRecord opens the notice for a start with no record: the names were
// taken from .env. It names the computers seen lately whose recorded origin
// .env does not serve.
func (r *Recorder) RaiseNoRecord(ctx context.Context) error {
	if r.Notices == nil {
		return nil
	}
	var total int
	var names []string
	err := r.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.name FROM devices d
			WHERE d.agent_public_key IS NOT NULL AND d.agent_uninstalled_at IS NULL
			  AND d.agent_last_seen_at > now() - make_interval(secs => $1)
			  AND d.agent_last_origin IS NOT NULL AND lower(d.agent_last_origin) NOT IN ($2, $3)
			ORDER BY d.name, d.id`, SeenWithin.Seconds(), strings.ToLower(r.Console), strings.ToLower(r.Mesh))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var n string
			if err := rows.Scan(&n); err != nil {
				return err
			}
			total++
			if len(names) < MaxNamed {
				names = append(names, n)
			}
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	detail := "No record of this server's previous names was found; the names were taken from .env (" + r.Console + ")."
	if total > 0 {
		detail += fmt.Sprintf(" %d computer(s) seen in the last 30 days reached the server at another name: %s", total, strings.Join(names, ", "))
		if total > len(names) {
			detail += ", and more"
		}
		detail += "."
	}
	detail += " If the names are wrong, put the previous names back in .env and restart, then move from Settings > Names. Nothing was moved."
	return r.Notices.RaisePlatformNotice(ctx, NoticeNoRecord, r.ID, "No record of this server's previous names", detail)
}
