package collectedlogsapi

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// registerLive mounts the live view and the charts (ADR-0060 amendment).
func (a *API) registerLive(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/logs/stream", a.stream)
	r("GET /api/v1/logs/overview", a.overview)
}

func idList(r *http.Request, name string, most int) ([]uuid.UUID, error) {
	s := r.URL.Query().Get(name)
	if s == "" {
		return nil, nil
	}
	parts := strings.Split(s, ",")
	if len(parts) > most {
		return nil, apperr.Invalid(name, "too many values")
	}
	out := make([]uuid.UUID, 0, len(parts))
	for _, p := range parts {
		id, err := uuid.Parse(strings.TrimSpace(p))
		if err != nil {
			return nil, apperr.Invalid(name, "is not an id")
		}
		out = append(out, id)
	}
	return out, nil
}

func csvList(r *http.Request, name string) []string {
	s := r.URL.Query().Get(name)
	if s == "" {
		return nil
	}
	var out []string
	for _, p := range strings.Split(s, ",") {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

// scopeFilters reads the filters a live view and an overview share.
func scopeFilters(r *http.Request) (orgs, sites, devices []uuid.UUID, err error) {
	if orgs, err = idList(r, "organizations", 50); err != nil {
		return
	}
	if sites, err = idList(r, "sites", 200); err != nil {
		return
	}
	devices, err = idList(r, "devices", 200)
	return
}

func fleetQueryOf(r *http.Request) (logstore.FleetQuery, error) {
	var q logstore.FleetQuery
	var err error
	if q.Orgs, q.Sites, q.Devices, err = scopeFilters(r); err != nil {
		return q, err
	}
	v := r.URL.Query()
	q.Sources, q.Apps, q.Levels, q.Codes = csvList(r, "sources"), csvList(r, "apps"), csvList(r, "levels"), csvList(r, "codes")
	q.OS, q.Text = v.Get("os"), strings.TrimSpace(v.Get("q"))
	q.User, q.Address, q.Process, q.Hash, q.Service = v.Get("user"), v.Get("address"), v.Get("process"), v.Get("hash"), v.Get("service")
	return q, nil
}

// stream is the live view: server-sent events, one "events" message for each
// batch that passes the filters, and a comment every fifteen seconds so that
// proxies keep the connection. It ends when the browser leaves. While it is
// open the agents of the devices it names are asked to upload every two
// seconds.
func (a *API) stream(w http.ResponseWriter, r *http.Request) error {
	q, err := fleetQueryOf(r)
	if err != nil {
		return err
	}
	c := httpapi.Caller(r)
	sub, follow, err := a.svc.Tail(r.Context(), c, q)
	if err != nil {
		return mapErr(err)
	}
	defer sub.Close()
	rc := http.NewResponseController(w)
	h := w.Header()
	h.Set("Content-Type", "text/event-stream")
	h.Set("Cache-Control", "no-store")
	h.Set("X-Accel-Buffering", "no")
	h.Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)
	write := func(format string, args ...any) bool {
		_ = rc.SetWriteDeadline(time.Now().Add(15 * time.Second))
		if _, err := fmt.Fprintf(w, format, args...); err != nil { //nolint:gosec // an event stream of JSON frames (text/event-stream, nosniff), never HTML
			return false
		}
		return rc.Flush() == nil
	}
	a.svc.Renew(follow)
	if !write("event: ready\ndata: {\"followed\":%d}\n\n", len(follow)) {
		return nil
	}
	renew := time.NewTicker(logstore.FollowLease / 3)
	ping := time.NewTicker(15 * time.Second)
	defer renew.Stop()
	defer ping.Stop()
	for {
		select {
		case <-r.Context().Done():
			return nil
		case <-renew.C:
			a.svc.Renew(follow)
		case <-ping.C:
			if n := sub.Dropped(); n > 0 {
				if !write("event: dropped\ndata: {\"events\":%d}\n\n", n) {
					return nil
				}
			}
			if !write(": keep-alive\n\n") {
				return nil
			}
		case batch := <-sub.C:
			// Everything waiting goes in one message.
			for more := true; more && len(batch) < 500; {
				select {
				case b := <-sub.C:
					batch = append(batch, b...)
				default:
					more = false
				}
			}
			named, err := a.svc.Names(r.Context(), c, batch)
			if err != nil {
				return nil //nolint:nilerr // the view ends; the browser reconnects
			}
			data, err := json.Marshal(named)
			if err != nil {
				return nil //nolint:nilerr // see above
			}
			if !write("event: events\ndata: %s\n\n", data) {
				return nil
			}
			if n := sub.Dropped(); n > 0 {
				if !write("event: dropped\ndata: {\"events\":%d}\n\n", n) {
					return nil
				}
			}
		}
	}
}

// overview answers with the charts.
func (a *API) overview(w http.ResponseWriter, r *http.Request) error {
	var q logstore.OverviewQuery
	var err error
	if q.Orgs, q.Sites, q.Devices, err = scopeFilters(r); err != nil {
		return err
	}
	v := r.URL.Query()
	q.Sources, q.Apps, q.Levels = csvList(r, "sources"), csvList(r, "apps"), csvList(r, "levels")
	q.OS, q.Facets = v.Get("os"), v.Get("facets") == "1"
	for name, dst := range map[string]*time.Time{"since": &q.Since, "until": &q.Until} {
		if s := v.Get(name); s != "" {
			t, err := time.Parse(time.RFC3339, s)
			if err != nil {
				return apperr.Invalid(name, "must be a time such as 2026-11-27T10:00:00Z")
			}
			*dst = t
		}
	}
	o, err := a.svc.Overview(r.Context(), httpapi.Caller(r), q)
	if err != nil {
		return mapErr(err)
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, o)
	return nil
}
