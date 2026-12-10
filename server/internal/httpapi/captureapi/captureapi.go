// Package captureapi exposes packet capture to the console (ADR-0110): start,
// stop, list and delete captures, download one, and the relay to the packet
// viewer. Starting, opening, downloading and deleting a capture ask for a
// second factor; each is audited by the capture service.
package captureapi

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/capture"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the routes.
type API struct {
	svc      *capture.Service
	viewer   *capture.Viewer
	sessions *httpapi.Sessions
}

// New builds the API.
func New(svc *capture.Service, viewer *capture.Viewer, sessions *httpapi.Sessions) *API {
	return &API{svc: svc, viewer: viewer, sessions: sessions}
}

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	const dev = "/api/v1/devices/{id}"
	step := func(h httpapi.HandlerFunc) http.Handler {
		return httpapi.RequireActive(a.sessions.RequireStepUp(httpapi.Handle(h)))
	}
	plain := func(h httpapi.HandlerFunc) http.Handler { return httpapi.RequireActive(httpapi.Handle(h)) }
	mux.Handle("GET "+dev+"/capture/interfaces", plain(a.interfaces))
	mux.Handle("POST "+dev+"/capture/interfaces/refresh", plain(a.refresh))
	mux.Handle("GET "+dev+"/captures", plain(a.list))
	mux.Handle("POST "+dev+"/captures", step(a.start))
	mux.Handle("GET /api/v1/captures/{id}", plain(a.get))
	mux.Handle("POST /api/v1/captures/{id}/stop", plain(a.stop))
	mux.Handle("DELETE /api/v1/captures/{id}", step(a.remove))
	mux.Handle("GET /api/v1/captures/{id}/download", step(a.download))
	mux.Handle("POST /api/v1/captures/{id}/open", step(a.open))
	mux.Handle("POST /api/v1/captures/{id}/rpc", step(a.rpc))
	mux.Handle("POST /api/v1/captures/{id}/close", plain(a.closeViewer))
}

func (a *API) interfaces(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	l, err := a.svc.Interfaces(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"interfaces": l})
	return nil
}

func (a *API) refresh(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	j, err := a.svc.RefreshInterfaces(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	l, err := a.svc.List(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"captures": l})
	return nil
}

func (a *API) start(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in capture.StartInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	c, err := a.svc.Start(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, c)
	return nil
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	c, err := a.svc.Get(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, c)
	return nil
}

func (a *API) stop(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	c, err := a.svc.Stop(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, c)
	return nil
}

func (a *API) remove(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.Delete(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// download sends the capture file, named for what it holds.
func (a *API) download(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	o, err := a.svc.Open(r.Context(), httpapi.Caller(r), id, "download")
	if err != nil {
		return err
	}
	f, err := os.Open(o.Path) //nolint:gosec // the path the service built from a capture id the caller may read
	if err != nil {
		return httpapi.Conflict("capture_gone", "The capture's file is no longer on the server.")
	}
	defer func() { _ = f.Close() }()
	ext := "pcap"
	var magic [4]byte
	if _, err := io.ReadFull(f, magic[:]); err == nil && magic == [4]byte{0x0a, 0x0d, 0x0d, 0x0a} {
		ext = "pcapng"
	}
	_, _ = f.Seek(0, io.SeekStart)
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Disposition", `attachment; filename="capture-`+id.String()[:8]+`.`+ext+`"`)
	w.Header().Set("Cache-Control", "no-store")
	http.ServeContent(w, r, "", o.CreatedAt, f)
	return nil
}

// open audits the view and opens the capture in the viewer; it answers with
// sharkd's status: the frame count and the columns.
func (a *API) open(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	o, err := a.svc.Open(r.Context(), httpapi.Caller(r), id, "view")
	if err != nil {
		return err
	}
	res, err := a.viewer.Do(r.Context(), id, o.Path, capture.Request{Method: "status"})
	if err != nil {
		return viewerError(err)
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]json.RawMessage{"status": res})
	return nil
}

type rpcInput struct {
	Method string         `json:"method"`
	Params map[string]any `json:"params"`
}

// rpc relays one allowed request to sharkd.
func (a *API) rpc(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in rpcInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	req, err := capture.Clean(capture.Request{Method: in.Method, Params: in.Params})
	if err != nil {
		return err
	}
	o, err := a.svc.Authorize(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	res, err := a.viewer.Do(r.Context(), id, o.Path, req)
	if err != nil {
		return viewerError(err)
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]json.RawMessage{"result": res})
	return nil
}

// closeViewer ends the viewer's session of a capture.
func (a *API) closeViewer(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if _, err := a.svc.Authorize(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	a.viewer.Close(id)
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// viewerError makes what sharkd said an error the console shows: a display
// filter that does not parse is the person's, not a failure.
func viewerError(err error) error {
	var ve *capture.ViewerError
	if errors.As(err, &ve) {
		msg := strings.TrimSpace(ve.Message)
		return &httpapi.Error{Status: http.StatusUnprocessableEntity, Code: "viewer_error", Message: msg}
	}
	return err
}
