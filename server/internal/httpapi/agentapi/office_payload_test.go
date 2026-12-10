package agentapi

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

type fakeOfficeFiles struct {
	dir string
	id  uuid.UUID
}

func (f fakeOfficeFiles) Open(_ context.Context, id uuid.UUID, name string) (*os.File, int64, error) {
	if id != f.id || name != "Office/Data/v64.cab" {
		return nil, 0, apperr.NotFound()
	}
	fh, err := os.Open(filepath.Join(f.dir, "v64.cab"))
	if err != nil {
		return nil, 0, err
	}
	st, _ := fh.Stat()
	return fh, st.Size(), nil
}

// An agent downloads a file of a payload from the byte it names, so that a break resumes; nothing outside the payload
// is served and a retired device gets nothing.
func TestOfficePayloadDownload(t *testing.T) {
	dir := t.TempDir()
	body := []byte("0123456789abcdefghij")
	if err := os.WriteFile(filepath.Join(dir, "v64.cab"), body, 0o600); err != nil {
		t.Fatal(err)
	}
	id := uuid.New()
	a := (&API{}).WithOfficePayloads(fakeOfficeFiles{dir: dir, id: id})
	get := func(a *API, id uuid.UUID, file, offset string, retired bool) (int, []byte) {
		q := url.Values{"file": {file}, "offset": {offset}}
		r := httptest.NewRequest(http.MethodGet, agentproto.PathOfficePayload(id.String(), file, 0)[:len("/api/agent/v1/office/payload/")+36]+"?"+q.Encode(), nil)
		r.SetPathValue("id", id.String())
		w := httptest.NewRecorder()
		err := a.downloadOfficePayload(w, r, &agents.Device{Retired: retired}, nil)
		if err != nil {
			if errors.Is(err, httpapi.ErrNotFound) || errors.Is(err, apperr.ErrNotFound) {
				return http.StatusNotFound, nil
			}
			return http.StatusInternalServerError, nil
		}
		return w.Code, w.Body.Bytes()
	}
	if code, got := get(a, id, "Office/Data/v64.cab", "0", false); code != http.StatusOK || !bytes.Equal(got, body) {
		t.Fatalf("whole: %d %q", code, got)
	}
	if code, got := get(a, id, "Office/Data/v64.cab", "12", false); code != http.StatusOK || !bytes.Equal(got, body[12:]) {
		t.Fatalf("resumed: %d %q", code, got)
	}
	if code, got := get(a, id, "Office/Data/v64.cab", "20", false); code != http.StatusOK || len(got) != 0 {
		t.Fatalf("at the end: %d %q", code, got)
	}
	for name, c := range map[string]struct {
		id           uuid.UUID
		file, offset string
		retired      bool
		api          *API
	}{
		"past the end":   {id, "Office/Data/v64.cab", "21", false, a},
		"negative":       {id, "Office/Data/v64.cab", "-1", false, a},
		"not a number":   {id, "Office/Data/v64.cab", "x", false, a},
		"another file":   {id, "Office/Data/other.cab", "0", false, a},
		"another id":     {uuid.New(), "Office/Data/v64.cab", "0", false, a},
		"retired":        {id, "Office/Data/v64.cab", "0", true, a},
		"not configured": {id, "Office/Data/v64.cab", "0", false, &API{}},
	} {
		if code, _ := get(c.api, c.id, c.file, c.offset, c.retired); code != http.StatusNotFound {
			t.Errorf("%s: %d, want 404", name, code)
		}
	}
}
