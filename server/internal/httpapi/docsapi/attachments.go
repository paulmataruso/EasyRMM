package docsapi

import (
	"context"
	"errors"
	"io"
	"mime"
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

func (a *API) registerAttachments(r func(string, httpapi.HandlerFunc)) {
	r("POST /api/v1/attachments", a.upload)
	r("GET /api/v1/attachments", a.listAttachments)
	r("GET /api/v1/attachments/{id}", a.getAttachment)
	r("GET /api/v1/attachments/{id}/content", a.content)
	r("GET /api/v1/attachments/{id}/preview", a.preview)
	r("GET /api/v1/attachments/{id}/thumbnail", a.thumbnail)
	r("DELETE /api/v1/attachments/{id}", a.deleteAttachment)
	r("POST /api/v1/attachments/{id}/restore", a.restoreAttachment)

	r("GET /api/v1/organizations/{id}/documentation/usage", a.usage)
	r("PUT /api/v1/organizations/{id}/documentation/quota", a.setQuota)
	r("PUT /api/v1/documentation/storage-limit", a.setStorageLimit)
}

func subjectOf(r *http.Request) (string, uuid.UUID, error) {
	return docs.ParseSubject(r.URL.Query().Get("subject"))
}

// upload receives the file whole before any transaction begins: at most
// four uploads at once per server process and two per person are held in
// memory, 25 MiB each.
func (a *API) upload(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := subjectOf(r)
	if err != nil {
		return err
	}
	var replaces *uuid.UUID
	if v := r.URL.Query().Get("replaces"); v != "" {
		x, err := uuid.Parse(v)
		if err != nil {
			return apperr.Invalid("replaces", "The ID is not valid.")
		}
		replaces = &x
	}
	c := httpapi.Caller(r)
	target, err := a.svc.UploadTarget(r.Context(), c, kind, id)
	if err != nil {
		return err
	}
	tooLarge := &httpapi.Error{Status: http.StatusRequestEntityTooLarge, Code: "file_too_large", Message: "The file is larger than 25 MiB."}
	if r.ContentLength > docs.MaxAttachmentSize {
		return tooLarge
	}
	release, err := a.svc.AcquireUpload(c)
	if err != nil {
		return err
	}
	defer release()
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, docs.MaxAttachmentSize))
	if err != nil {
		var big *http.MaxBytesError
		if errors.As(err, &big) {
			return tooLarge
		}
		return apperr.Invalid("file", "The file could not be read.")
	}
	x, err := a.svc.Upload(r.Context(), c, target, r.Header.Get("X-File-Name"), body, replaces)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, x)
	return nil
}

func (a *API) listAttachments(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := subjectOf(r)
	if err != nil {
		return err
	}
	var trash bool
	switch r.URL.Query().Get("deleted") {
	case "", "false":
	case "true":
		trash = true
	default:
		return apperr.Invalid("deleted", "Use true or false.")
	}
	items, err := a.svc.ListAttachments(r.Context(), httpapi.Caller(r), kind, id, trash)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.Attachment]{Items: items})
	return nil
}

func (a *API) getAttachment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	x, err := a.svc.GetAttachment(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

// fileHeaders are what every answer with file content carries: nothing is
// ever served as HTML or SVG on the console's origin.
func fileHeaders(w http.ResponseWriter, contentType string) {
	h := w.Header()
	h.Set("Content-Type", contentType)
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Content-Security-Policy", "default-src 'none'; sandbox")
	h.Set("Cache-Control", "private, no-store")
}

func (a *API) content(w http.ResponseWriter, r *http.Request) error { return a.stream(w, r, false) }
func (a *API) preview(w http.ResponseWriter, r *http.Request) error { return a.stream(w, r, true) }

// stream sends a file with its headers and length first and then one
// chunk at a time, holding no transaction between chunks. A file whose
// chunk is missing or whose hash does not match is cut off before its
// last byte, so that the browser, knowing the length, marks the download
// failed.
func (a *API) stream(w http.ResponseWriter, r *http.Request, preview bool) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	st, err := a.svc.Open(r.Context(), httpapi.Caller(r), id, preview)
	if err != nil {
		return err
	}
	defer st.Close()
	if preview {
		fileHeaders(w, st.ContentType)
		w.Header().Set("Content-Disposition", "inline")
	} else {
		fileHeaders(w, "application/octet-stream")
		disp := mime.FormatMediaType("attachment", map[string]string{"filename": st.Name})
		if disp == "" {
			disp = "attachment"
		}
		w.Header().Set("Content-Disposition", disp)
	}
	w.Header().Set("Content-Length", strconv.FormatInt(st.Size, 10))
	w.WriteHeader(http.StatusOK)
	if err := st.Copy(r.Context(), flushWriter{w}); err != nil {
		if errors.Is(err, context.Canceled) {
			return nil
		}
		panic(http.ErrAbortHandler)
	}
	return nil
}

// flushWriter sends each chunk on at once instead of buffering the file.
type flushWriter struct{ w http.ResponseWriter }

func (f flushWriter) Write(p []byte) (int, error) {
	n, err := f.w.Write(p)
	if err == nil {
		if fl, ok := f.w.(http.Flusher); ok {
			fl.Flush()
		}
	}
	return n, err
}

func (a *API) thumbnail(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	b, err := a.svc.Thumbnail(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	fileHeaders(w, "image/png")
	w.Header().Set("Content-Disposition", "inline")
	w.Header().Set("Content-Length", strconv.Itoa(len(b)))
	_, _ = w.Write(b) //nolint:gosec // a PNG the server rendered, sent as an image with nosniff
	return nil
}

func (a *API) deleteAttachment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteAttachment(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) restoreAttachment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.RestoreAttachment(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) usage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	u, err := a.svc.GetUsage(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, u)
	return nil
}

func (a *API) setQuota(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		QuotaBytes int64 `json:"quotaBytes"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.SetQuota(r.Context(), httpapi.Caller(r), id, in.QuotaBytes); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) setStorageLimit(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		LimitBytes int64 `json:"limitBytes"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.SetStorageLimit(r.Context(), httpapi.Caller(r), in.LimitBytes); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}
