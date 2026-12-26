// Package serverlogapi exposes the server's own log (ADR-0124). The log spans
// every organization, so its one route is for super administrators.
package serverlogapi

import (
	"context"
	"net/http"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/serverlog"
)

// Log is what the route reads (serverlog.Store).
type Log interface {
	List(ctx context.Context, q serverlog.Query) ([]serverlog.Line, string, error)
	Dropped() serverlog.Dropped
}

// API serves the route.
type API struct{ log Log }

// New builds the API.
func New(log Log) *API { return &API{log: log} }

// Register mounts the route.
func (a *API) Register(mux *http.ServeMux) {
	mux.Handle("GET /api/v1/server-log", httpapi.RequireActive(httpapi.Handle(a.list)))
}

type page struct {
	httpapi.List[serverlog.Line]
	RetentionDays int               `json:"retentionDays"`
	MaxLines      int               `json:"maxLines"`
	Dropped       serverlog.Dropped `json:"dropped"`
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	id := httpapi.IdentityFrom(r.Context())
	if id == nil || !id.Principal.IsSuperAdmin() {
		return apperr.ErrForbidden
	}
	q, err := query(r)
	if err != nil {
		return err
	}
	lines, next, err := a.log.List(r.Context(), q)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, page{
		List:          httpapi.List[serverlog.Line]{Items: lines, Next: next},
		RetentionDays: int(serverlog.Retention / (24 * time.Hour)),
		MaxLines:      serverlog.MaxLines,
		Dropped:       a.log.Dropped(),
	})
	return nil
}

func query(r *http.Request) (serverlog.Query, error) {
	v := r.URL.Query()
	q := serverlog.Query{Level: v.Get("level"), Text: strings.TrimSpace(v.Get("q")), RequestID: strings.TrimSpace(v.Get("requestId"))}
	switch q.Level {
	case "":
		q.Level = serverlog.LevelAll
	case serverlog.LevelAll, serverlog.LevelWarnings, serverlog.LevelErrors:
	default:
		return q, apperr.Invalid("level", "must be all, warnings or errors")
	}
	switch v.Get("routine") {
	case "", "hide":
		q.HideWeb = true
	case "show":
	default:
		return q, apperr.Invalid("routine", "must be hide or show")
	}
	if len(q.Text) > 200 || strings.ContainsRune(q.Text, 0) {
		return q, apperr.Invalid("q", "must be at most 200 characters")
	}
	if len(q.RequestID) > 64 || strings.ContainsRune(q.RequestID, 0) {
		return q, apperr.Invalid("requestId", "must be at most 64 characters")
	}
	for name, at := range map[string]*time.Time{"from": &q.From, "to": &q.To} {
		if s := v.Get(name); s != "" {
			t, err := time.Parse(time.RFC3339, s)
			if err != nil {
				return q, apperr.Invalid(name, "must be a time such as 2026-01-31T13:00:00Z")
			}
			*at = t
		}
	}
	var err error
	if q.Before, err = httpapi.QueryInt(r, "before", 0, 0, 1<<62); err != nil {
		return q, err
	}
	q.Limit, err = httpapi.QueryCount(r, "limit", 100, 1, 500)
	return q, err
}
