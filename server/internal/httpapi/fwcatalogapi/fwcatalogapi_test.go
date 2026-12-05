package fwcatalogapi

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

func get(t *testing.T, query string) (int, []fwcatalog.Entry) {
	t.Helper()
	w := httptest.NewRecorder()
	r := httptest.NewRequest(http.MethodGet, "/api/v1/firewall/library"+query, nil)
	if err := New().list(w, r); err != nil {
		return http.StatusUnprocessableEntity, nil
	}
	var body httpapi.List[fwcatalog.Entry]
	if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	return w.Code, body.Items
}

func TestListAnswersTheLibrary(t *testing.T) {
	code, all := get(t, "")
	if code != http.StatusOK || len(all) != len(fwcatalog.List()) {
		t.Fatalf("all: %d, %d entries", code, len(all))
	}
	_, lin := get(t, "?platform=linux")
	_, win := get(t, "?platform=windows")
	if len(lin) == 0 || len(win) <= len(lin) || len(lin) >= len(all) {
		t.Errorf("platform filter: linux %d, windows %d, all %d", len(lin), len(win), len(all))
	}
	if code, _ := get(t, "?platform=mac"); code == http.StatusOK {
		t.Error("an unknown platform was accepted")
	}
}

func TestRouteNeedsASession(t *testing.T) {
	mux := http.NewServeMux()
	New().Register(mux)
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/api/v1/firewall/library", nil))
	if w.Code == http.StatusNotFound || w.Code == http.StatusOK {
		t.Errorf("signed-out request answered %d; the route needs a session", w.Code)
	}
}
