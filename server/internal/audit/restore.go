package audit

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The audit log across restores (ADR-0062).

const (
	// AppendLock is the advisory lock easyrmm_audit_append holds.
	AppendLock = 4417355204181

	// MaxID is 2^53, the largest integer that JSON readers using doubles hold
	// exactly. No record gets an ID this large.
	MaxID int64 = 1 << 53

	// LeadLimit is how far the newest ID may lead the database clock before
	// the server reports it.
	LeadLimit = 5 * time.Minute
	// LeadInterval is how often the lead is checked, and LeadReportEvery how
	// often it is recorded while it lasts.
	LeadInterval    = time.Hour
	LeadReportEvery = 24 * time.Hour

	// DiscardedSlack is how far ahead of the clock a given discarded ID may
	// be before it is refused as a likely mistake.
	DiscardedSlack = 24 * time.Hour

	// ActionRestored and ActionIDsAhead are the system records this adds.
	ActionRestored = "audit_log.restored"
	ActionIDsAhead = "audit_log.ids_ahead"
)

// ErrRestoreUnfinished reports a database whose restore has not finished: the
// audit log has no primary key yet, and pg_restore makes keys last.
var ErrRestoreUnfinished = errors.New("a restore of the database is unfinished")

// ErrIdentityMissing reports a database that has the audit log's identity
// table but no row in it.
var ErrIdentityMissing = errors.New("the audit log's identity row is missing: if the database was restored, say so in the console (Settings, Audit log) or run `easyrmm-server audit restored`")

// Head is the discarded database's last record, as `audit head` prints it.
type Head struct {
	ID   int64
	Hash string // 64 hexadecimal digits, or "" for none
}

// String is the form `audit head` prints and --discarded takes.
func (h Head) String() string {
	if h.Hash == "" {
		return fmt.Sprintf("%d:none", h.ID)
	}
	return fmt.Sprintf("%d:%s", h.ID, h.Hash)
}

var hashPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

// ParseHead reads "<id>:<64 hex digits>" or "<id>:none".
func ParseHead(s string) (Head, error) {
	idText, hash, ok := strings.Cut(s, ":")
	if !ok {
		return Head{}, fmt.Errorf("%q is not <id>:<hash> or <id>:none", s)
	}
	id, err := strconv.ParseInt(idText, 10, 64)
	if err != nil || id < 0 {
		return Head{}, fmt.Errorf("%q: the ID must be a whole number, 0 or more", s)
	}
	if id >= MaxID {
		return Head{}, fmt.Errorf("%q: the ID is 2^53 or more", s)
	}
	switch {
	case hash == "none":
		hash = ""
	case !hashPattern.MatchString(hash):
		return Head{}, fmt.Errorf("%q: the hash must be 64 hexadecimal digits or none", s)
	}
	return Head{ID: id, Hash: hash}, nil
}

// HeadCommand is `audit head`: the highest ID handed out (the newest record's
// ID, the sequence's last value, or 0) and the newest record's hash. It
// refuses as the runtime role, which cannot read either, rather than print a
// wrong head.
func HeadCommand(ctx context.Context, conn *pgx.Conn) (Head, error) {
	var h Head
	err := inTx(ctx, conn, func(tx pgx.Tx) error {
		var owner bool
		if err := tx.QueryRow(ctx, `SELECT pg_has_role(current_user, 'easyrmm_owner', 'USAGE')
			OR coalesce((SELECT rolsuper FROM pg_roles WHERE rolname = current_user), false)`).Scan(&owner); err != nil {
			return err
		}
		if !owner {
			return errors.New("connect as the database owner (EASYRMM_DATABASE_MIGRATION_URL): the runtime role cannot read the head")
		}
		var hash []byte
		if err := tx.QueryRow(ctx, `
			SELECT greatest(coalesce((SELECT id FROM audit_log ORDER BY id DESC LIMIT 1), 0),
			                coalesce(pg_sequence_last_value('public.audit_log_id_seq'::regclass), 0)),
			       (SELECT entry_hash FROM audit_log ORDER BY id DESC LIMIT 1)`).Scan(&h.ID, &hash); err != nil {
			return err
		}
		if hash != nil {
			h.Hash = hex.EncodeToString(hash)
		}
		return nil
	})
	return h, err
}

func inTx(ctx context.Context, conn *pgx.Conn, fn func(pgx.Tx) error) error {
	tx, err := conn.Begin(ctx)
	if err != nil {
		return err
	}
	if err := fn(tx); err != nil {
		_ = tx.Rollback(context.WithoutCancel(ctx))
		return err
	}
	return tx.Commit(ctx)
}

// identity is the cluster and table the log lives in.
type identity struct {
	cluster string
	table   uint32
}

func liveIdentity(ctx context.Context, tx pgx.Tx) (identity, error) {
	var id identity
	err := tx.QueryRow(ctx, `SELECT (SELECT system_identifier::text FROM pg_control_system()), 'public.audit_log'::regclass::oid`).
		Scan(&id.cluster, &id.table)
	return id, err
}

// storedIdentity reads the identity row. ok is false when it is missing.
func storedIdentity(ctx context.Context, tx pgx.Tx) (id identity, ok bool, err error) {
	err = tx.QueryRow(ctx, `SELECT cluster_id, table_oid FROM audit_log_identity`).Scan(&id.cluster, &id.table)
	if errors.Is(err, pgx.ErrNoRows) {
		return identity{}, false, nil
	}
	return id, err == nil, err
}

func hasIdentityTable(ctx context.Context, tx pgx.Tx) (bool, error) {
	var ok bool
	err := tx.QueryRow(ctx, `SELECT to_regclass('public.audit_log_identity') IS NOT NULL`).Scan(&ok)
	return ok, err
}

func hasPrimaryKey(ctx context.Context, tx pgx.Tx) (bool, error) {
	var ok bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM pg_index WHERE indrelid = 'public.audit_log'::regclass AND indisprimary)`).Scan(&ok)
	return ok, err
}

// OptionError is an option of `audit restored` that is refused. The console
// shows it against the field named.
type OptionError struct{ Field, Msg string }

func (e *OptionError) Error() string { return e.Msg }

// RestoredOptions are the options of `audit restored`.
type RestoredOptions struct {
	Discarded    *Head
	ResumesAfter *int64
	Force        bool
}

// CheckStart is the server's check at start, before migrations. It returns
// the new record's ID when it recorded a restore, or 0. conn must be the
// owner. A database without an identity table (a dump from before ADR-0062)
// passes: the migration makes the table.
func CheckStart(ctx context.Context, conn *pgx.Conn, log *slog.Logger) (int64, error) {
	var recorded int64
	err := inTx(ctx, conn, func(tx pgx.Tx) error {
		has, err := hasIdentityTable(ctx, tx)
		if err != nil || !has {
			return err
		}
		// Concurrent starts make one record: the second finds the row
		// rewritten once it has the lock.
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(AppendLock)); err != nil {
			return err
		}
		if ok, err := hasPrimaryKey(ctx, tx); err != nil {
			return err
		} else if !ok {
			return ErrRestoreUnfinished
		}
		stored, ok, err := storedIdentity(ctx, tx)
		if err != nil {
			return err
		}
		if !ok {
			return ErrIdentityMissing
		}
		live, err := liveIdentity(ctx, tx)
		if err != nil {
			return err
		}
		if stored == live {
			return nil
		}
		recorded, err = recordRestored(ctx, tx, RestoredOptions{}, &stored, live)
		return err
	})
	if err == nil && recorded != 0 {
		log.Warn("the database was restored: recorded audit_log.restored", "id", recorded)
	}
	return recorded, err
}

// Restored is the `audit restored` command. It returns the new record's ID.
func Restored(ctx context.Context, conn *pgx.Conn, o RestoredOptions) (int64, error) {
	var id int64
	err := inTx(ctx, conn, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(AppendLock)); err != nil {
			return err
		}
		if ok, err := hasPrimaryKey(ctx, tx); err != nil {
			return err
		} else if !ok {
			return ErrRestoreUnfinished
		}
		var stored *identity
		if has, err := hasIdentityTable(ctx, tx); err != nil {
			return err
		} else if has {
			s, ok, err := storedIdentity(ctx, tx)
			if err != nil {
				return err
			}
			if ok {
				stored = &s
			}
		}
		live, err := liveIdentity(ctx, tx)
		if err != nil {
			return err
		}
		if o.ResumesAfter != nil && stored != nil && *stored != live {
			return &OptionError{Field: "resumesAfter", Msg: "--resumes-after is for a restore that was not detected: appends were refused until this restore was recorded, so the restored head is the newest record"}
		}
		id, err = recordRestored(ctx, tx, o, stored, live)
		return err
	})
	return id, err
}

type headRecord struct {
	id  int64
	at  time.Time
	sum []byte
}

func recordRestored(ctx context.Context, tx pgx.Tx, o RestoredOptions, stored *identity, live identity) (int64, error) {
	detectedBy := "operator"
	switch {
	case stored == nil:
	case stored.cluster != live.cluster:
		detectedBy = "cluster"
	case stored.table != live.table:
		detectedBy = "table"
	}

	// The restored head, and the record written after it.
	var head headRecord
	var firstAfter *int64
	found := true
	if o.ResumesAfter != nil {
		err := tx.QueryRow(ctx, `SELECT id, occurred_at, entry_hash FROM audit_log WHERE id = $1`, *o.ResumesAfter).
			Scan(&head.id, &head.at, &head.sum)
		if errors.Is(err, pgx.ErrNoRows) {
			return 0, &OptionError{Field: "resumesAfter", Msg: fmt.Sprintf("--resumes-after %d: there is no such record in the log", *o.ResumesAfter)}
		} else if err != nil {
			return 0, err
		}
		if err := tx.QueryRow(ctx, `SELECT min(id) FROM audit_log WHERE id > $1`, head.id).Scan(&firstAfter); err != nil {
			return 0, err
		}
	} else {
		err := tx.QueryRow(ctx, `SELECT id, occurred_at, entry_hash FROM audit_log ORDER BY id DESC LIMIT 1`).
			Scan(&head.id, &head.at, &head.sum)
		if errors.Is(err, pgx.ErrNoRows) {
			found = false
		} else if err != nil {
			return 0, err
		}
	}
	var resumes any
	if found {
		resumes = map[string]any{
			"id": head.id, "occurredAt": head.at.UTC().Format(time.RFC3339Nano), "entryHash": hex.EncodeToString(head.sum),
		}
	}

	var discarded any
	nothing := false
	if d := o.Discarded; d != nil {
		if d.ID >= MaxID {
			return 0, &OptionError{Field: "discarded", Msg: "--discarded: the ID is 2^53 or more"}
		}
		if !o.Force {
			var lead int64
			if err := tx.QueryRow(ctx, `SELECT $1::bigint - (extract(epoch FROM clock_timestamp()) * 1000000)::bigint`, d.ID).Scan(&lead); err != nil {
				return 0, err
			}
			if ahead := time.Duration(lead) * time.Microsecond; ahead > DiscardedSlack {
				return 0, &OptionError{Field: "discarded", Msg: fmt.Sprintf("--discarded: ID %d is %s ahead of the database's clock, which is likely a mistake; add --force if it is right",
					d.ID, ahead.Round(time.Second))}
			}
		}
		var hash any
		if d.Hash != "" {
			hash = d.Hash
			nothing = found && d.Hash == hex.EncodeToString(head.sum)
		}
		discarded = map[string]any{"lastId": d.ID, "entryHash": hash}
		// Move the sequence past the discarded ID, for the releases that
		// take IDs from it alone.
		if d.ID > 0 {
			if _, err := tx.Exec(ctx, `SELECT setval('public.audit_log_id_seq',
				greatest($1::bigint, coalesce(pg_sequence_last_value('public.audit_log_id_seq'::regclass), 0)), true)`, d.ID); err != nil {
				return 0, err
			}
		}
	}

	forwarding := []any{}
	rows, err := tx.Query(ctx, `SELECT host || ':' || port, last_id FROM syslog_destinations WHERE carries_audit`)
	if err != nil {
		return 0, err
	}
	for rows.Next() {
		var dest string
		var pos int64
		if err := rows.Scan(&dest, &pos); err != nil {
			rows.Close()
			return 0, err
		}
		forwarding = append(forwarding, map[string]any{"destination": dest, "restoredPosition": pos})
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return 0, err
	}

	var previous any
	if stored != nil {
		previous = map[string]any{"cluster": stored.cluster, "table": stored.table}
	}
	details := map[string]any{
		"detectedBy":   detectedBy,
		"previous":     previous,
		"current":      map[string]any{"cluster": live.cluster, "table": live.table},
		"resumesAfter": resumes, "firstAfterId": firstAfter,
		"discarded": discarded, "nothingDiscarded": nothing,
		"forwarding": forwarding,
	}

	// Write the row first: the append refuses while it does not match. A
	// database from before ADR-0062 has no table; its migration makes it.
	if has, err := hasIdentityTable(ctx, tx); err != nil {
		return 0, err
	} else if has {
		if _, err := tx.Exec(ctx, `INSERT INTO audit_log_identity (id, cluster_id, table_oid) VALUES (true, $1, $2)
			ON CONFLICT (id) DO UPDATE SET cluster_id = $1, table_oid = $2`, live.cluster, live.table); err != nil {
			return 0, err
		}
	}
	if err := New(nil, nil).Write(ctx, tx, Event{
		Actor: SystemActor("audit restored"), Action: ActionRestored, TargetType: "audit_log",
		Outcome: Success, Details: details,
	}); err != nil {
		return 0, err
	}
	var id int64
	err = tx.QueryRow(ctx, `SELECT id FROM audit_log ORDER BY id DESC LIMIT 1`).Scan(&id)
	return id, err
}

// CheckLead compares the newest ID with the database's clock. A lead of more
// than LeadLimit is logged, and recorded as audit_log.ids_ahead at most once
// a LeadReportEvery. It reports whether it recorded.
func (l *Logger) CheckLead(ctx context.Context, log *slog.Logger) (bool, error) {
	var newest, leadUS int64
	var last *time.Time
	err := l.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT newest_id, lead_us, last_reported FROM easyrmm_audit_lead()`).Scan(&newest, &leadUS, &last)
	})
	if err != nil {
		return false, fmt.Errorf("audit: checking the ID lead: %w", err)
	}
	lead := time.Duration(leadUS) * time.Microsecond
	if lead <= LeadLimit {
		return false, nil
	}
	log.Warn("audit record IDs lead the database clock: the clock went back, and a restore from before then needs `audit restored --discarded`",
		"lead", lead.Round(time.Second).String(), "newest_id", newest)
	if last != nil && l.now().Sub(*last) < LeadReportEvery {
		return false, nil
	}
	err = l.Record(ctx, Event{
		Actor: SystemActor("audit"), Action: ActionIDsAhead, TargetType: "audit_log", Outcome: Success,
		Details: map[string]any{"leadSeconds": int64(lead / time.Second), "newestId": newest},
	})
	return err == nil, err
}

// RunLeadCheck checks at start and then every LeadInterval until ctx ends.
func (l *Logger) RunLeadCheck(ctx context.Context, log *slog.Logger) {
	t := time.NewTicker(LeadInterval)
	defer t.Stop()
	for {
		if _, err := l.CheckLead(ctx, log); err != nil && ctx.Err() == nil {
			log.Warn("checking the audit ID lead failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// Restore is one restore in the log, for Verify integrity.
type Restore struct {
	ID           int64      `json:"id"`
	OccurredAt   time.Time  `json:"occurredAt"`
	Action       string     `json:"action"`
	ResumesAfter *ResumedAt `json:"resumesAfter"`
	FirstAfterID *int64     `json:"firstAfterId"`
	// Discarded is "yes", "no" or "unknown".
	Discarded string `json:"discarded"`
}

// ResumedAt is the restored head a restore names.
type ResumedAt struct {
	ID         int64     `json:"id"`
	OccurredAt time.Time `json:"occurredAt"`
}

// Restores lists every audit_log.restored and updater.rolled_back in the
// whole log.
func (l *Logger) Restores(ctx context.Context) ([]Restore, error) {
	out := []Restore{}
	err := l.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, occurred_at, action, details FROM easyrmm_audit_restores()`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var r Restore
			var d map[string]any
			if err := rows.Scan(&r.ID, &r.OccurredAt, &r.Action, &d); err != nil {
				return err
			}
			fillRestore(&r, d)
			out = append(out, r)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, fmt.Errorf("audit: listing restores: %w", err)
	}
	return out, nil
}

func fillRestore(r *Restore, d map[string]any) {
	r.Discarded = "unknown"
	if m, ok := d["resumesAfter"].(map[string]any); ok {
		ra := &ResumedAt{}
		if f, ok := m["id"].(float64); ok {
			ra.ID = int64(f)
		}
		if s, ok := m["occurredAt"].(string); ok {
			ra.OccurredAt, _ = time.Parse(time.RFC3339Nano, s)
		}
		r.ResumesAfter = ra
	}
	if f, ok := d["firstAfterId"].(float64); ok {
		v := int64(f)
		r.FirstAfterID = &v
	}
	switch {
	case d["nothingDiscarded"] == true:
		r.Discarded = "no"
	case d["discarded"] != nil:
		r.Discarded = "yes"
	case r.Action == "updater.rolled_back" && d["discardedHead"] != nil && d["discardedHead"] != "unknown":
		r.Discarded = "yes"
	}
}
