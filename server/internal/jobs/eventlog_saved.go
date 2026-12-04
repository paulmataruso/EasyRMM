package jobs

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/paulmataruso/easyrmm/internal/eventrules"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Saved searches (ADR-0068, Presets, counts and saved searches): a person's
// own filters with a name, up to 50 each, in a table under row-level security
// by user. A saved search never keeps the text of a search: it keeps every other
// filter and that it had text, and the text is typed again each time it is run.

// MaxSavedSearches is how many a person keeps.
const MaxSavedSearches = 50

// SavedFilter is the filter a saved search keeps: a query's, without its text
// and its cursor.
type SavedFilter struct {
	Channels   []string               `json:"channels"`
	Levels     []int                  `json:"levels,omitempty"`
	IDs        []eventrules.IDRange   `json:"ids,omitempty"`
	ExcludeIDs []eventrules.IDRange   `json:"excludeIds,omitempty"`
	Providers  []string               `json:"providers,omitempty"`
	Tasks      []int                  `json:"tasks,omitempty"`
	Keywords   string                 `json:"keywords,omitempty"`
	Time       *eventrules.TimeFilter `json:"time,omitempty"`
}

// SavedSearch is one saved search.
type SavedSearch struct {
	ID        uuid.UUID   `json:"id"`
	Name      string      `json:"name"`
	Filter    SavedFilter `json:"filter"`
	HasText   bool        `json:"hasText"`
	CreatedAt time.Time   `json:"createdAt"`
}

// SavedSearchRequest makes a saved search. HasText says the search had text,
// which is not sent and not kept.
type SavedSearchRequest struct {
	Name    string      `json:"name"`
	Filter  SavedFilter `json:"filter"`
	HasText bool        `json:"hasText"`
}

// savedScope checks the caller may use the event viewer anywhere, and runs fn
// in a transaction restricted to their own rows.
func (s *Service) savedTx(ctx context.Context, c access.Caller, write bool, fn func(pgx.Tx) error) error {
	if c.IsSystem() || c.Actor.ID == uuid.Nil {
		return apperr.Forbidden()
	}
	if sc := scopeOf(c, rbac.PermEventlogView); !sc.All && len(sc.Orgs) == 0 && len(sc.Sites) == 0 {
		return apperr.Forbidden()
	}
	body := func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT set_config('easyrmm.user_id', $1, true)`, c.Actor.ID.String()); err != nil {
			return err
		}
		return fn(tx)
	}
	if write {
		return s.db.InTx(ctx, c.Scope, body)
	}
	return s.db.ReadTx(ctx, c.Scope, body)
}

// ListSavedSearches returns the caller's saved searches, by name.
func (s *Service) ListSavedSearches(ctx context.Context, c access.Caller) ([]SavedSearch, error) {
	out := []SavedSearch{}
	err := s.savedTx(ctx, c, false, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, name, filter, has_text, created_at FROM eventlog_saved_searches ORDER BY lower(name)`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var v SavedSearch
			var raw []byte
			if err := rows.Scan(&v.ID, &v.Name, &raw, &v.HasText, &v.CreatedAt); err != nil {
				return err
			}
			if err := json.Unmarshal(raw, &v.Filter); err != nil {
				continue // a filter this build cannot read is left out, not an error
			}
			out = append(out, v)
		}
		return rows.Err()
	})
	return out, err
}

// CreateSavedSearch keeps a filter under a name. The filter is checked as a
// query's is; the name is the person's own and unique among theirs.
func (s *Service) CreateSavedSearch(ctx context.Context, c access.Caller, req SavedSearchRequest) (*SavedSearch, error) {
	name := strings.TrimSpace(req.Name)
	if n := utf8.RuneCountInString(name); n < 1 || n > 100 || !utf8.ValidString(name) || strings.ContainsRune(name, 0) {
		return nil, apperr.Invalid("name", "Give the search a name of 1 to 100 characters.")
	}
	f := req.Filter
	f.Channels = eventrules.DedupeChannels(f.Channels)
	in := eventrules.Input{V: eventrules.InputVersion, Op: eventrules.OpQuery, Rules: eventrules.Version, Channels: f.Channels, Levels: f.Levels, IDs: f.IDs,
		ExcludeIDs: f.ExcludeIDs, Providers: f.Providers, Tasks: f.Tasks, Keywords: f.Keywords, Time: f.Time}
	if err := in.Check(); err != nil {
		return nil, apperr.Invalid("filter", strings.TrimPrefix(err.Error(), "eventrules: the event log input is not valid: "))
	}
	raw, err := json.Marshal(f)
	if err != nil {
		return nil, err
	}
	var v SavedSearch
	err = s.savedTx(ctx, c, true, func(tx pgx.Tx) error {
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM eventlog_saved_searches`).Scan(&n); err != nil {
			return err
		}
		if n >= MaxSavedSearches {
			return apperr.Conflict("too_many_searches", "You keep 50 saved searches. Delete one to save another.")
		}
		return tx.QueryRow(ctx, `INSERT INTO eventlog_saved_searches (user_id, name, filter, has_text) VALUES ($1, $2, $3, $4)
			RETURNING id, name, created_at`, c.Actor.ID, name, raw, req.HasText).Scan(&v.ID, &v.Name, &v.CreatedAt)
	})
	var pg *pgconn.PgError
	if errors.As(err, &pg) && pg.Code == "23505" {
		return nil, apperr.Conflict("name_taken", "You already have a saved search with that name.")
	}
	if err != nil {
		return nil, err
	}
	v.Filter, v.HasText = f, req.HasText
	return &v, nil
}

// DeleteSavedSearch removes one of the caller's saved searches.
func (s *Service) DeleteSavedSearch(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.savedTx(ctx, c, true, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `DELETE FROM eventlog_saved_searches WHERE id = $1`, id)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return apperr.NotFound()
		}
		return nil
	})
}
