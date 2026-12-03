package jobs

import (
	"context"
	"fmt"
	"maps"
	"slices"
	"sort"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/scriptlib"
)

// lockBuiltinScripts makes servers that start together write the built-in
// scripts one after the other.
const lockBuiltinScripts = 0x45524d4d534c4942 // "ERMMSLIB"

// maxBuiltinKey is the longest key the table takes.
const maxBuiltinKey = 120

// maxSyncKeys bounds the keys an audit record of a sync names, so that the
// record stays far below the size at which the log keeps only its length.
const maxSyncKeys = 50

// BuiltinSync says what a sync of the built-in scripts changed.
type BuiltinSync struct {
	Added   int
	Updated int
	Removed int
	// Repinned is how many pins of a script's text (scheduled tasks) the
	// sync moved to the text it wrote.
	Repinned int
	// Orphaned is how many things still name a script the sync removed.
	Orphaned int
}

// BuiltinFollower is something that pins a library script by the hash of
// its text, as a scheduled task does. The sync tells it, inside its own
// transaction, of each built-in script whose text it replaces and of each
// it removes.
type BuiltinFollower interface {
	// BuiltinTextChanged moves every pin of the script that held the old
	// text's hash to the new text's, and names what it moved. A pin that
	// held any other hash was out of step before the sync and stays so.
	BuiltinTextChanged(ctx context.Context, tx pgx.Tx, script uuid.UUID, oldSHA256, newSHA256 string) ([]string, error)
	// BuiltinRemoved names what still points at a script the sync is about
	// to delete.
	BuiltinRemoved(ctx context.Context, tx pgx.Tx, script uuid.UUID) ([]string, error)
}

// FollowBuiltinScripts registers a follower; call it before the first sync.
func (s *Service) FollowBuiltinScripts(f BuiltinFollower) {
	s.followers = append(s.followers, f)
}

// Changed reports whether the sync wrote anything.
func (b BuiltinSync) Changed() bool { return b.Added+b.Updated+b.Removed > 0 }

// builtinRow is a built-in script as the table has it.
type builtinRow struct {
	id          uuid.UUID
	name        string
	description string
	shell       string
	body        string
	timeout     int
	category    string
}

// SyncBuiltinScripts makes the scripts table hold exactly the given built-in
// scripts (ADR-0094); the server calls it at start with the library it was
// built with. In one transaction, under a lock: a script whose key is new is
// added at the shared level, without an author; one whose name, description,
// shell, text, timeout or category differ is updated, and only then does its
// updated_at move; one whose key the list no longer has is deleted. A row
// keeps its id for as long as its key exists, so the favorites and the
// scheduled tasks that point at it stay with it. Jobs keep their own copy of
// what they ran.
//
// A scheduled task pins the hash of its script's text, and fails its runs
// once that text is changed, until someone has read the change and saved the
// task again. For a built-in script the sync moves that pin itself, in the
// same transaction as the text: every follower (FollowBuiltinScripts) whose
// pin held the old text's hash gets the new one. A built-in script's text
// is reviewed and released with EasyRMM, and upgrading is the administrator's
// decision to take it; a check that silently stops running after an upgrade
// is the worse failure. A pin that was already out of step, because the task
// was saved against yet another text, stays out of step and flagged. What
// still names a script the sync removes is counted and named in the audit
// record; the task itself says why its runs fail (package schedule).
//
// A second call with the same list changes nothing. A call that changed
// something writes one audit record, as the system. Any error leaves the
// tables as they were.
func (s *Service) SyncBuiltinScripts(ctx context.Context, scripts []scriptlib.Script) (BuiltinSync, error) {
	want := make(map[string]builtinRow, len(scripts))
	keys := make([]string, 0, len(scripts))
	for _, sc := range scripts {
		row := builtinRow{
			name: cleanText(sc.Name, false), description: cleanText(sc.Description, true), shell: sc.Shell,
			body: normalizeBody(sc.Body), timeout: sc.TimeoutSeconds, category: sc.Category,
		}
		// What the server would refuse of anyone's script, it refuses of its own.
		f := apperr.Fields{}
		f.Check(sc.Key != "" && len(sc.Key) <= maxBuiltinKey, "key", "Use a key of 1 to 120 characters.")
		validateScript(f, row.name, row.description, row.shell, false, row.body, row.timeout)
		f.Check(validCategory(row.category), "category", categoryMessage)
		if _, dup := want[sc.Key]; dup {
			f.Add("key", "Another built-in script has this key.")
		}
		if len(f) > 0 {
			return BuiltinSync{}, fmt.Errorf("the built-in script %q cannot be stored: %v", sc.Key, map[string]string(f))
		}
		want[sc.Key] = row
		keys = append(keys, sc.Key)
	}
	sort.Strings(keys)

	var out BuiltinSync
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		out = BuiltinSync{}
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(lockBuiltinScripts)); err != nil {
			return err
		}
		have, err := builtinRows(ctx, tx)
		if err != nil {
			return err
		}
		var updated, removed, repinned, orphaned []string
		for _, key := range keys {
			w := want[key]
			cur, ok := have[key]
			delete(have, key)
			switch {
			case !ok:
				if _, err := tx.Exec(ctx, `INSERT INTO scripts (builtin_key, name, description, shell, body, timeout_seconds, category)
					VALUES ($1, $2, $3, $4, $5, $6, $7)`, key, w.name, w.description, w.shell, w.body, w.timeout, w.category); err != nil {
					return fmt.Errorf("adding %s: %w", key, err)
				}
				out.Added++
			case cur.name != w.name || cur.description != w.description || cur.shell != w.shell || cur.body != w.body ||
				cur.timeout != w.timeout || cur.category != w.category:
				if _, err := tx.Exec(ctx, `UPDATE scripts SET name = $2, description = $3, shell = $4, pwsh_fallback = false, body = $5,
						timeout_seconds = $6, category = $7, updated_by = NULL
					WHERE id = $1`, cur.id, w.name, w.description, w.shell, w.body, w.timeout, w.category); err != nil {
					return fmt.Errorf("updating %s: %w", key, err)
				}
				out.Updated++
				updated = append(updated, key)
				// The pins that were in step with the old text follow it.
				if cur.body != w.body {
					for _, f := range s.followers {
						names, err := f.BuiltinTextChanged(ctx, tx, cur.id, bodyHash(cur.body), bodyHash(w.body))
						if err != nil {
							return fmt.Errorf("moving the pins of %s: %w", key, err)
						}
						repinned = append(repinned, names...)
					}
				}
			}
		}
		// What is left is in the table and no longer in the library.
		gone := slices.Sorted(maps.Keys(have))
		for _, key := range gone {
			cur := have[key]
			for _, f := range s.followers {
				names, err := f.BuiltinRemoved(ctx, tx, cur.id)
				if err != nil {
					return fmt.Errorf("asking what names %s: %w", key, err)
				}
				orphaned = append(orphaned, names...)
			}
			if _, err := tx.Exec(ctx, `DELETE FROM scripts WHERE id = $1`, cur.id); err != nil {
				return fmt.Errorf("removing %s: %w", key, err)
			}
			out.Removed++
			removed = append(removed, key)
		}
		out.Repinned, out.Orphaned = len(repinned), len(orphaned)
		if !out.Changed() {
			return nil
		}
		details := map[string]any{"added": out.Added, "updated": out.Updated, "removed": out.Removed, "total": len(keys)}
		// Which scripts an upgrade changed or took away, which scheduled
		// tasks it moved to the new text and which it left without a script
		// is what a reader of the log asks next; the scripts it added are
		// the rest of the library.
		for name, list := range map[string][]string{"updatedKeys": updated, "removedKeys": removed, "repinnedTasks": repinned, "orphanedTasks": orphaned} {
			if len(list) > 0 {
				sort.Strings(list)
				details[name] = list[:min(len(list), maxSyncKeys)]
			}
		}
		// How many pins moved and how many tasks lost their script, in full:
		// the names above are capped.
		if out.Repinned > 0 {
			details["repinned"] = out.Repinned
		}
		if out.Orphaned > 0 {
			details["orphaned"] = out.Orphaned
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: audit.SystemActor("script-library"), Action: "script.builtin_sync", Outcome: audit.Success,
			TargetType: "script", Details: details,
		})
	})
	if err != nil {
		return BuiltinSync{}, fmt.Errorf("writing the built-in scripts: %w", err)
	}
	return out, nil
}

// builtinRows reads the built-in scripts the table has, by key.
func builtinRows(ctx context.Context, tx pgx.Tx) (map[string]builtinRow, error) {
	rows, err := tx.Query(ctx, `SELECT builtin_key, id, name, description, shell, body, timeout_seconds, category
		FROM scripts WHERE builtin_key IS NOT NULL`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	have := map[string]builtinRow{}
	for rows.Next() {
		var key string
		var r builtinRow
		if err := rows.Scan(&key, &r.id, &r.name, &r.description, &r.shell, &r.body, &r.timeout, &r.category); err != nil {
			return nil, err
		}
		have[key] = r
	}
	return have, rows.Err()
}
