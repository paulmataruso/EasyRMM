package incidentapi

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/enginecreds"
)

type fakeEngine struct {
	ops []string
	err error
	st  enginecreds.Status
}

func (f *fakeEngine) Status() (enginecreds.Status, error) { return f.st, f.err }
func (f *fakeEngine) Request(_ context.Context, _ audit.Actor, op string, statements, keyRing bool) (string, error) {
	f.ops = append(f.ops, op+":"+boolWord(statements)+","+boolWord(keyRing))
	return "req-1", f.err
}

func boolWord(b bool) string {
	if b {
		return "yes"
	}
	return "no"
}

func TestEngineHandlers(t *testing.T) {
	f := &fakeEngine{st: enginecreds.Status{Available: true, Last: &enginecreds.Result{ID: "a", Result: "replaced", Kept: true}}}
	a := &API{engine: f}
	post := func(h func(http.ResponseWriter, *http.Request) error, body string) (*httptest.ResponseRecorder, error) {
		w := httptest.NewRecorder()
		r := httptest.NewRequest(http.MethodPost, "/x", strings.NewReader(body))
		r.Header.Set("Content-Type", "application/json")
		return w, h(w, r)
	}
	w, err := post(a.engineStatus, "")
	var v engineView
	if err != nil || json.Unmarshal(w.Body.Bytes(), &v) != nil || !v.Available || v.Last == nil || !v.Last.Kept || v.RequestID != "" {
		t.Fatalf("status %s, %v", w.Body, err)
	}
	w, err = post(a.engineRequest("replace"), `{"statements":true,"keyRing":false}`)
	if err != nil || w.Code != http.StatusAccepted || !strings.Contains(w.Body.String(), `"requestId":"req-1"`) {
		t.Fatalf("replace %d %s, %v", w.Code, w.Body, err)
	}
	for _, op := range []string{"rollback", "finish"} {
		if _, err := post(a.engineRequest(op), ""); err != nil {
			t.Fatalf("%s: %v", op, err)
		}
	}
	if got := strings.Join(f.ops, " "); got != "replace:yes,no rollback:no,no finish:no,no" {
		t.Errorf("requests %s", got)
	}
	if _, err := post(a.engineRequest("replace"), `{"statements":`); err == nil {
		t.Error("a broken body was accepted")
	}
	f.err = apperr.Conflict("x", "no")
	for name, h := range map[string]func(http.ResponseWriter, *http.Request) error{"status": a.engineStatus, "request": a.engineRequest("finish")} {
		if _, err := post(h, `{}`); err == nil {
			t.Errorf("%s swallowed the error", name)
		}
	}
	off := &API{}
	for name, h := range map[string]func(http.ResponseWriter, *http.Request) error{"status": off.engineStatus, "request": off.engineRequest("finish")} {
		if _, err := post(h, `{}`); !errors.Is(err, apperr.ErrNotFound) {
			t.Errorf("%s with no engine: %v", name, err)
		}
	}
	if New(nil).WithEngine(nil).engine != nil {
		t.Error("a nil service was added")
	}
}
