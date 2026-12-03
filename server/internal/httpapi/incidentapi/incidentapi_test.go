package incidentapi

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/pki"
	"github.com/paulmataruso/easyrmm/server/internal/remote"
	"github.com/paulmataruso/easyrmm/server/internal/tlsauthority"
)

type fakeRemote struct {
	calls []string
	err   error
	st    remote.RekeyStatus
}

func (f *fakeRemote) Status(context.Context) (remote.RekeyStatus, error) { return f.st, f.err }
func (f *fakeRemote) Replace(context.Context, audit.Actor) error {
	f.calls = append(f.calls, "replace")
	return f.err
}
func (f *fakeRemote) Rollback(context.Context, audit.Actor) error {
	f.calls = append(f.calls, "rollback")
	return f.err
}
func (f *fakeRemote) Finish(context.Context, audit.Actor) error {
	f.calls = append(f.calls, "finish")
	return f.err
}
func (f *fakeRemote) Apply(context.Context) error { f.calls = append(f.calls, "apply"); return f.err }

type fakeAuthority struct {
	calls  []string
	err    error
	strand bool
}

func (f *fakeAuthority) st() tlsauthority.Status {
	return tlsauthority.Status{Phase: pki.PhaseBoth, BeganAt: time.Unix(1, 0), Old: "aa", New: "bb", Total: 3,
		Agents: tlsauthority.Counts{OldOnly: 1, Both: 2}}
}
func (f *fakeAuthority) Status(context.Context) (tlsauthority.Status, error) { return f.st(), f.err }
func (f *fakeAuthority) Begin(context.Context, audit.Actor) (tlsauthority.Status, error) {
	f.calls = append(f.calls, "begin")
	return f.st(), f.err
}
func (f *fakeAuthority) Resend(context.Context) error {
	f.calls = append(f.calls, "resend")
	return f.err
}
func (f *fakeAuthority) Switch(_ context.Context, _ audit.Actor, strand bool) (tlsauthority.Status, error) {
	f.calls, f.strand = append(f.calls, "switch"), strand
	return f.st(), f.err
}
func (f *fakeAuthority) Rollback(context.Context, audit.Actor) (tlsauthority.Status, error) {
	f.calls = append(f.calls, "rollback")
	return f.st(), f.err
}
func (f *fakeAuthority) Finish(context.Context, audit.Actor) (tlsauthority.Status, error) {
	f.calls = append(f.calls, "finish")
	return f.st(), f.err
}
func (f *fakeAuthority) Remove(context.Context, audit.Actor) (tlsauthority.Status, error) {
	f.calls = append(f.calls, "remove")
	st := f.st()
	st.Removal = &tlsauthority.Removal{Old: "aa", At: time.Unix(2, 0), Remaining: 4, Total: 9}
	st.Agents.Patch = tlsauthority.PatchCounts{Old: 1, New: 2, Other: 3}
	return st, f.err
}

func TestRemoteKeysHandlers(t *testing.T) {
	f := &fakeRemote{st: remote.RekeyStatus{Pending: true, Connected: true}}
	a := &API{remote: f}
	for name, h := range map[string]func(http.ResponseWriter, *http.Request) error{
		"replace": a.remoteDo(func(ctx context.Context, by audit.Actor) error { return f.Replace(ctx, by) }),
		"finish":  a.remoteDo(func(ctx context.Context, by audit.Actor) error { return f.Finish(ctx, by) }),
	} {
		w := httptest.NewRecorder()
		if err := h(w, httptest.NewRequest(http.MethodPost, "/x", nil)); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		var out struct {
			Pending   bool `json:"pending"`
			Connected bool `json:"connected"`
		}
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil || !out.Pending || !out.Connected {
			t.Errorf("%s: %s", name, w.Body)
		}
	}
	if len(f.calls) != 2 {
		t.Errorf("calls %v", f.calls)
	}
	f.err = apperr.Conflict("x", "no")
	if err := a.remoteDo(func(ctx context.Context, by audit.Actor) error { return f.Rollback(ctx, by) })(httptest.NewRecorder(), httptest.NewRequest(http.MethodPost, "/x", nil)); err == nil {
		t.Error("an error from the replacer was swallowed")
	}
	if err := a.remoteStatus(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/x", nil)); err == nil {
		t.Error("a status error was swallowed")
	}
	// Without remote access every route is not found.
	off := &API{}
	if err := off.remoteStatus(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/x", nil)); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("remote off: %v", err)
	}
	if err := off.remoteDo(func(context.Context, audit.Actor) error { return nil })(httptest.NewRecorder(), httptest.NewRequest(http.MethodPost, "/x", nil)); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("remote off: %v", err)
	}
}

func TestAuthorityHandlers(t *testing.T) {
	f := &fakeAuthority{}
	a := &API{authority: f}
	post := func(h func(http.ResponseWriter, *http.Request) error, body string) (*httptest.ResponseRecorder, error) {
		w := httptest.NewRecorder()
		r := httptest.NewRequest(http.MethodPost, "/x", strings.NewReader(body))
		r.Header.Set("Content-Type", "application/json")
		return w, h(w, r)
	}
	w, err := post(a.authorityStatus, "")
	if err != nil {
		t.Fatal(err)
	}
	var v authorityView
	if err := json.Unmarshal(w.Body.Bytes(), &v); err != nil || v.Phase != "both" || v.Agents.OldOnly != 1 || v.Agents.Both != 2 || v.Total != 3 || v.BeganAt == nil || v.Old != "aa" || v.New != "bb" {
		t.Fatalf("status: %s", w.Body)
	}
	for _, name := range []string{"begin", "rollback", "finish"} {
		h := a.authorityDo(func(ctx context.Context, by audit.Actor, _ bool) (tlsauthority.Status, error) {
			switch name {
			case "begin":
				return f.Begin(ctx, by)
			case "rollback":
				return f.Rollback(ctx, by)
			}
			return f.Finish(ctx, by)
		})
		if _, err := post(h, ""); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
	if _, err := post(a.authoritySwitch, `{"strand":true}`); err != nil || !f.strand {
		t.Fatalf("switch with strand: %v %v", err, f.strand)
	}
	if _, err := post(a.authoritySwitch, `{"strand":`); err == nil {
		t.Error("a broken body was accepted")
	}
	if _, err := post(a.authorityResend, ""); err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(f.calls, ","); got != "begin,rollback,finish,switch,resend" {
		t.Errorf("calls %s", got)
	}
	f.err = apperr.Conflict("x", "no")
	for name, h := range map[string]func(http.ResponseWriter, *http.Request) error{
		"status": a.authorityStatus, "switch": a.authoritySwitch, "resend": a.authorityResend,
		"do": a.authorityDo(func(ctx context.Context, by audit.Actor, _ bool) (tlsauthority.Status, error) {
			return f.Begin(ctx, by)
		}),
	} {
		if _, err := post(h, `{}`); err == nil {
			t.Errorf("%s swallowed the error", name)
		}
	}
	off := &API{}
	for name, h := range map[string]func(http.ResponseWriter, *http.Request) error{
		"status": off.authorityStatus, "switch": off.authoritySwitch, "resend": off.authorityResend,
		"do": off.authorityDo(nil),
	} {
		if _, err := post(h, `{}`); !errors.Is(err, apperr.ErrNotFound) {
			t.Errorf("%s with the authority off: %v", name, err)
		}
	}
}

func TestWithoutAComponentNothingIsAdded(t *testing.T) {
	a := New(nil).WithRemoteKeys(nil).WithAuthority(nil)
	if a.remote != nil || a.authority != nil {
		t.Error("a nil component was added")
	}
}
