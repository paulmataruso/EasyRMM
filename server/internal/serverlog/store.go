package serverlog

import (
	"context"
	"encoding/json"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

const (
	// Retention is how long a line is kept.
	Retention = 14 * 24 * time.Hour
	// MaxLines bounds the table when something logs far more than usual.
	MaxLines = 1_000_000
)

// Levels a list can be limited to.
const (
	LevelAll      = "all"
	LevelWarnings = "warnings"
	LevelErrors   = "errors"
)

// notRoutine is every line but the one for a web request that worked. It is
// the predicate of the index server_log_notable, word for word.
const notRoutine = `(message <> 'http request' OR status IS NULL OR status >= 400)`

// Line is one stored line.
type Line struct {
	ID         int64           `json:"id,string"`
	At         time.Time       `json:"at"`
	Level      string          `json:"level"`
	Message    string          `json:"message"`
	Attrs      json.RawMessage `json:"attrs"`
	RequestID  string          `json:"requestId,omitempty"`
	Method     string          `json:"method,omitempty"`
	Path       string          `json:"path,omitempty"`
	Status     *int            `json:"status,omitempty"`
	DurationMs *int64          `json:"durationMs,omitempty"`
}

// Query selects lines, newest first. A zero field does not narrow.
type Query struct {
	// Level is LevelAll, LevelWarnings (warnings and errors) or LevelErrors.
	Level string
	// Text is looked for in the message, the path and the attributes.
	Text      string
	HideWeb   bool
	RequestID string
	From, To  time.Time
	// Before pages back: only lines with a lower ID.
	Before int64
	Limit  int
}

// Store reads and trims the stored lines.
type Store struct {
	db  *database.DB
	rec *Recorder
}

// NewStore makes a Store.
func NewStore(db *database.DB) *Store { return &Store{db: db} }

// Use names the recorder that fills the table, for its count of lost lines.
func (s *Store) Use(rec *Recorder) { s.rec = rec }

// Dropped counts the lines lost since the server started.
func (s *Store) Dropped() Dropped {
	if s.rec == nil {
		return Dropped{}
	}
	return s.rec.Dropped()
}

// List returns up to q.Limit lines, and the cursor of the page after them.
func (s *Store) List(ctx context.Context, q Query) ([]Line, string, error) {
	var where []string
	var args []any
	arg := func(v any) string {
		args = append(args, v)
		return "$" + strconv.Itoa(len(args))
	}
	switch q.Level {
	case LevelErrors:
		where = append(where, "level >= 8")
	case LevelWarnings:
		where = append(where, "level >= 4")
	}
	if q.HideWeb {
		where = append(where, notRoutine)
	}
	if q.RequestID != "" {
		where = append(where, "request_id = "+arg(q.RequestID))
	}
	if q.Text != "" {
		p := arg("%" + strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(q.Text) + "%")
		where = append(where, "(message ILIKE "+p+" OR path ILIKE "+p+" OR attrs::text ILIKE "+p+")")
	}
	if !q.From.IsZero() {
		where = append(where, "at >= "+arg(q.From))
	}
	if !q.To.IsZero() {
		where = append(where, "at <= "+arg(q.To))
	}
	if q.Before > 0 {
		where = append(where, "id < "+arg(q.Before))
	}
	sql := `SELECT id, at, level, message, attrs, request_id, method, path, status, duration_ms FROM server_log`
	if len(where) > 0 {
		sql += " WHERE " + strings.Join(where, " AND ")
	}
	sql += " ORDER BY id DESC LIMIT " + arg(q.Limit+1)

	lines := []Line{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, sql, args...)
		if err != nil {
			return err
		}
		var (
			l     Line
			level int
		)
		_, err = pgx.ForEachRow(rows, []any{&l.ID, &l.At, &level, &l.Message, &l.Attrs, &l.RequestID, &l.Method, &l.Path, &l.Status, &l.DurationMs}, func() error {
			l.Level = levelName(level)
			lines = append(lines, l)
			l.Attrs, l.Status, l.DurationMs = nil, nil, nil
			return nil
		})
		return err
	})
	if err != nil {
		return nil, "", err
	}
	next := ""
	if len(lines) > q.Limit {
		lines = lines[:q.Limit]
		next = strconv.FormatInt(lines[q.Limit-1].ID, 10)
	}
	return lines, next, nil
}

// levelName is slog's name of a level, without any offset.
func levelName(l int) string {
	switch {
	case l >= 8:
		return "error"
	case l >= 4:
		return "warn"
	case l >= 0:
		return "info"
	default:
		return "debug"
	}
}

// Purge removes lines past their retention, and the oldest beyond MaxLines.
func (s *Store) Purge(ctx context.Context) error {
	return s.purge(ctx, Retention, MaxLines)
}

func (s *Store) purge(ctx context.Context, keep time.Duration, most int) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM server_log WHERE at < now() - make_interval(secs => $1)`, keep.Seconds()); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `DELETE FROM server_log WHERE id <= (SELECT id FROM server_log ORDER BY id DESC OFFSET $1 LIMIT 1)`, most)
		return err
	})
}
