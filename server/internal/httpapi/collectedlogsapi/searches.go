package collectedlogsapi

import (
	"encoding/csv"
	"encoding/json"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// registerSearches mounts the routes of searches over many devices (ADR-0060,
// Searching and viewing).
func (a *API) registerSearches(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("POST /api/v1/logs/searches", a.startSearch)
	r("GET /api/v1/logs/searches", a.listSearches)
	r("GET /api/v1/logs/searches/{id}", a.getSearch)
	r("DELETE /api/v1/logs/searches/{id}", a.deleteSearch)
	r("GET /api/v1/logs/searches/{id}/export", a.exportSearch)
}

// startSearch runs a search of the caller's sites. It answers within ten
// seconds with what it has: a finished search, or a running one the console
// asks about by its id.
func (a *API) startSearch(w http.ResponseWriter, r *http.Request) error {
	var q logstore.FleetQuery
	if err := httpapi.DecodeJSON(w, r, &q); err != nil {
		return err
	}
	v, err := a.svc.Start(r.Context(), httpapi.Caller(r), q)
	if err != nil {
		return mapErr(err)
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, v)
	return nil
}

func (a *API) listSearches(w http.ResponseWriter, r *http.Request) error {
	list, err := a.svc.List(r.Context(), httpapi.Caller(r))
	if err != nil {
		return mapErr(err)
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": list})
	return nil
}

func (a *API) getSearch(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	offset, err := httpapi.QueryCount(r, "offset", 0, 0, logstore.MaxFleetLimit)
	if err != nil {
		return err
	}
	limit, err := httpapi.QueryCount(r, "limit", logstore.PageSize, 1, logstore.PageSize)
	if err != nil {
		return err
	}
	v, err := a.svc.Get(r.Context(), httpapi.Caller(r), id, offset, limit)
	if err != nil {
		return mapErr(err)
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, v)
	return nil
}

// deleteSearch stops a running search, or forgets a finished one.
func (a *API) deleteSearch(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.Cancel(httpapi.Caller(r), id); err != nil {
		return mapErr(err)
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// exportSearch runs a kept search again and sends up to 100,000 events as CSV
// or JSON lines. The search and its export are audited.
func (a *API) exportSearch(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	format := r.URL.Query().Get("format")
	if format != "csv" && format != "jsonl" {
		return apperr.Invalid("format", "Choose csv or jsonl.")
	}
	return mapErr(a.svc.Export(r.Context(), httpapi.Caller(r), id, func(events []logstore.ViewEvent, sensitive bool) error {
		name := "collected-logs-" + time.Now().UTC().Format("20060102-150405")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		if format == "jsonl" {
			w.Header().Set("Content-Type", "application/x-ndjson; charset=utf-8")
			w.Header().Set("Content-Disposition", `attachment; filename="`+name+`.jsonl"`)
			enc := json.NewEncoder(w)
			for _, e := range events {
				if err := enc.Encode(e); err != nil {
					return nil //nolint:nilerr // the client went away; the headers are sent
				}
			}
			return nil
		}
		w.Header().Set("Content-Type", "text/csv; charset=utf-8")
		w.Header().Set("Content-Disposition", `attachment; filename="`+name+`.csv"`)
		cw := csv.NewWriter(w)
		head := []string{"Time", "Organization", "Site", "Device", "Source", "Level", "Code", "Message", "Details"}
		if sensitive {
			head = append(head, "Command lines and script text")
		}
		_ = cw.Write(head)
		for _, e := range events {
			row := []string{e.Time.UTC().Format(time.RFC3339), e.OrgName, e.SiteName, e.DeviceName, e.Source, e.Level, e.ID, e.Message, pairs(e.Fields)}
			if sensitive {
				row = append(row, pairs(e.Sensitive))
			}
			for i := range row {
				row[i] = CSVCell(row[i])
			}
			if err := cw.Write(row); err != nil {
				return nil //nolint:nilerr // the client went away
			}
		}
		cw.Flush()
		return nil
	}))
}

// pairs writes fields as "name=value; name=value", by name.
func pairs(m map[string]string) string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	slices.Sort(keys)
	var b strings.Builder
	for i, k := range keys {
		if i > 0 {
			b.WriteString("; ")
		}
		fmt.Fprintf(&b, "%s=%s", k, m[k])
	}
	return b.String()
}

// CSVCell stops a spreadsheet from running a cell: one that begins with =, +,
// -, @, a tab or a carriage return gets a leading apostrophe.
func CSVCell(s string) string {
	if s != "" && strings.ContainsRune("=+-@\t\r", rune(s[0])) {
		return "'" + s
	}
	return s
}
