package agentapi

import (
	"context"
	"io"
	"net/http"
	"os"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// OfficePayloads serves the server's copy of the Office files to agents
// (officepayload.Service does).
type OfficePayloads interface {
	// Open opens one file of a ready payload and gives its size.
	Open(ctx context.Context, id uuid.UUID, name string) (*os.File, int64, error)
}

// WithOfficePayloads serves the files at agentproto.PathOfficePayload. Without
// it the route answers 404.
func (a *API) WithOfficePayloads(p OfficePayloads) *API {
	a.officePayloads = p
	return a
}

// downloadOfficePayload streams one file of a payload from the byte the query names, so that a
// download of several gigabytes resumes after a break. The request is signed (the query is part of what is signed), and the
// files are public Microsoft content that the job's signed manifest pins by size and hash.
func (a *API) downloadOfficePayload(w http.ResponseWriter, r *http.Request, d *agents.Device, _ []byte) error {
	if a.officePayloads == nil || d.Retired {
		return httpapi.ErrNotFound
	}
	id, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		return httpapi.ErrNotFound
	}
	offset, err := strconv.ParseInt(r.URL.Query().Get("offset"), 10, 64)
	if err != nil || offset < 0 {
		return httpapi.ErrNotFound
	}
	f, size, err := a.officePayloads.Open(r.Context(), id, r.URL.Query().Get("file"))
	if err != nil {
		return err
	}
	defer func() { _ = f.Close() }()
	if offset > size {
		return httpapi.ErrNotFound
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", strconv.FormatInt(size-offset, 10))
	if _, err := f.Seek(offset, io.SeekStart); err != nil {
		return err
	}
	_, _ = io.Copy(w, io.LimitReader(f, size-offset))
	return nil
}
