// Package pkgindex keeps the server's own searchable copy of the winget,
// Chocolatey, apt and dnf package lists (ADR-0107), so the console's package
// picker answers in milliseconds without a computer. Rows are public package
// metadata per package manager and OS release; they are refreshed daily from
// a fixed list of hosts, through the address policy, and on request.
package pkgindex

import (
	"context"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Package sources, the names the package picker sends.
const (
	SourceWinget = "winget"
	SourceChoco  = "choco"
	SourceApt    = "apt"
	SourceDnf    = "dnf"
)

// ReleaseAll is the release of the sources that do not depend on the OS.
const ReleaseAll = "all"

// Limits.
const (
	// MaxRows is the most rows one (source, release) may hold; a bigger answer
	// from upstream is refused as a whole.
	MaxRows = 400_000
	// MaxResults is how many results a search gives.
	MaxResults = 25

	batchSize = 2000
)

// Row is one package.
type Row struct {
	ID      string
	Name    string
	Version string
	Summary string
	Extra   string
}

// Hit is one search result.
type Hit struct {
	ID      string
	Name    string
	Version string
	Summary string
}

// Target is one index: a package source and an OS release.
type Target struct {
	Source  string
	Release string
}

// State says how one index stands.
type State struct {
	Target
	Rows      int
	FetchedAt *time.Time
	CheckedAt *time.Time
	Error     string
	// Validators is what upstream said about the data loaded last.
	Validators map[string]string
}

// Store is the index in PostgreSQL.
type Store struct{ db *database.DB }

// NewStore makes the store.
func NewStore(db *database.DB) *Store { return &Store{db: db} }

// GetState returns the state of a target; ok is false when it was never run.
func (s *Store) GetState(ctx context.Context, t Target) (st State, ok bool, err error) {
	st.Target = t
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		e := tx.QueryRow(ctx, `SELECT rows, fetched_at, checked_at, error, validators
			FROM package_index_state WHERE source = $1 AND release = $2`, t.Source, t.Release).
			Scan(&st.Rows, &st.FetchedAt, &st.CheckedAt, &st.Error, &st.Validators)
		if errors.Is(e, pgx.ErrNoRows) {
			return nil
		}
		ok = e == nil
		return e
	})
	return st, ok, err
}

// States lists every index's state, sorted by source and release.
func (s *Store) States(ctx context.Context) ([]State, error) {
	var out []State
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT source, release, rows, fetched_at, checked_at, error
			FROM package_index_state ORDER BY source, release`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var st State
			if err := rows.Scan(&st.Source, &st.Release, &st.Rows, &st.FetchedAt, &st.CheckedAt, &st.Error); err != nil {
				return err
			}
			out = append(out, st)
		}
		return rows.Err()
	})
	return out, err
}

// MarkChecked records that upstream was asked and said the data is unchanged.
func (s *Store) MarkChecked(ctx context.Context, t Target) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE package_index_state SET checked_at = now(), error = ''
			WHERE source = $1 AND release = $2`, t.Source, t.Release)
		return err
	})
}

// MarkFailed records a failed run for people to read; the rows stay.
func (s *Store) MarkFailed(ctx context.Context, t Target, msg string) error {
	if len(msg) > 300 {
		msg = msg[:300]
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO package_index_state (source, release, checked_at, error)
			VALUES ($1, $2, now(), $3)
			ON CONFLICT (source, release) DO UPDATE SET checked_at = now(), error = excluded.error`,
			t.Source, t.Release, msg)
		return err
	})
}

// Replace makes rows the whole content of the target. The rows are upserted
// and the ones this run did not see are deleted in one transaction, so a search
// sees the old index or the new one and never half of either: additions,
// version changes and removals all land at once.
func (s *Store) Replace(ctx context.Context, t Target, rows []Row, validators map[string]string) error {
	rows = dedupe(rows)
	if len(rows) > MaxRows {
		return errors.New("too many packages")
	}
	if validators == nil {
		validators = map[string]string{}
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		// One run at a time per target, on any server.
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 94))`, t.Source+"/"+t.Release); err != nil {
			return err
		}
		var gen int64
		if err := tx.QueryRow(ctx, `SELECT (extract(epoch FROM clock_timestamp()) * 1000000)::bigint`).Scan(&gen); err != nil {
			return err
		}
		for start := 0; start < len(rows); start += batchSize {
			chunk := rows[start:min(start+batchSize, len(rows))]
			n := len(chunk)
			ids, names, vers, sums, extras := make([]string, n), make([]string, n), make([]string, n), make([]string, n), make([]string, n)
			for i, r := range chunk {
				ids[i], names[i], vers[i], sums[i], extras[i] = r.ID, r.Name, r.Version, r.Summary, r.Extra
			}
			if _, err := tx.Exec(ctx, `INSERT INTO package_index (source, release, id, name, version, summary, extra, generation)
				SELECT $1, $2, u.id, u.name, u.version, u.summary, u.extra, $8
				FROM unnest($3::text[], $4::text[], $5::text[], $6::text[], $7::text[]) AS u(id, name, version, summary, extra)
				ON CONFLICT (source, release, id) DO UPDATE SET name = excluded.name, version = excluded.version,
					summary = excluded.summary, extra = excluded.extra, generation = excluded.generation`,
				t.Source, t.Release, ids, names, vers, sums, extras, gen); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM package_index WHERE source = $1 AND release = $2 AND generation <> $3`,
			t.Source, t.Release, gen); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO package_index_state (source, release, validators, rows, fetched_at, checked_at, error)
			VALUES ($1, $2, $3, $4, now(), now(), '')
			ON CONFLICT (source, release) DO UPDATE SET validators = excluded.validators, rows = excluded.rows,
				fetched_at = now(), checked_at = now(), error = ''`, t.Source, t.Release, validators, len(rows))
		return err
	})
}

// dedupe sorts rows by ID (the same lock order on every server) and keeps the
// last of rows that share an ID, so one statement never touches a row twice.
func dedupe(rows []Row) []Row {
	slices.SortStableFunc(rows, func(a, b Row) int { return strings.Compare(a.ID, b.ID) })
	out := rows[:0]
	for _, r := range rows {
		if n := len(out); n > 0 && out[n-1].ID == r.ID {
			out[n-1] = r
			continue
		}
		out = append(out, r)
	}
	return out
}

// likeEscape escapes the characters LIKE treats as patterns.
func likeEscape(s string) string {
	return strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(s)
}

// Search finds packages of one target: an ID or name that starts with the
// term first, then one that contains it, then near matches (a typo), at most
// MaxResults, and says whether there were more. ok is false when the target has
// no index yet.
func (s *Store) Search(ctx context.Context, t Target, q string) (hits []Hit, truncated bool, st State, ok bool, err error) {
	q = strings.ToLower(strings.TrimSpace(q))
	hits = []Hit{}
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		e := tx.QueryRow(ctx, `SELECT rows, fetched_at, checked_at, error FROM package_index_state
			WHERE source = $1 AND release = $2 AND rows > 0`, t.Source, t.Release).Scan(&st.Rows, &st.FetchedAt, &st.CheckedAt, &st.Error)
		if errors.Is(e, pgx.ErrNoRows) {
			return nil
		}
		if e != nil {
			return e
		}
		ok = true
		like := likeEscape(q)
		rows, e := tx.Query(ctx, `SELECT id, name, version, summary FROM package_index
			WHERE source = $1 AND release = $2 AND (search LIKE '%' || $3 || '%' ESCAPE '\' OR $4 <% search)
			ORDER BY CASE WHEN lower(id) LIKE $3 || '%' ESCAPE '\' THEN 0
			              WHEN lower(name) LIKE $3 || '%' ESCAPE '\' THEN 1
			              WHEN search LIKE '%' || $3 || '%' ESCAPE '\' THEN 2 ELSE 3 END,
			         word_similarity($4, search) DESC, char_length(id), id
			LIMIT $5`, t.Source, t.Release, like, q, MaxResults+1)
		if e != nil {
			return e
		}
		defer rows.Close()
		for rows.Next() {
			var h Hit
			if e := rows.Scan(&h.ID, &h.Name, &h.Version, &h.Summary); e != nil {
				return e
			}
			hits = append(hits, h)
		}
		return rows.Err()
	})
	if len(hits) > MaxResults {
		hits, truncated = hits[:MaxResults], true
	}
	st.Target = t
	return hits, truncated, st, ok, err
}
