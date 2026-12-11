package cabackupsapi

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/cabackups"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// fake records the last call and answers with err when it is set.
type fake struct {
	got      string
	err      error
	password string
	reason   string
	approval *uuid.UUID
	restore  cabackups.RestoreInput
	policy   cabackups.PolicyInput
	kind     cabackups.VerifyKind
	trigger  string
	limit    int
}

func (f *fake) GetPolicy(context.Context, access.Caller, uuid.UUID) (*cabackups.PolicyView, error) {
	f.got = "getPolicy"
	return &cabackups.PolicyView{}, f.err
}

func (f *fake) SetPolicy(_ context.Context, _ access.Caller, _ uuid.UUID, in cabackups.PolicyInput) (*cabackups.Policy, error) {
	f.got, f.policy = "setPolicy", in
	return &cabackups.Policy{}, f.err
}

func (f *fake) ListBackups(_ context.Context, _ access.Caller, device, org *uuid.UUID, limit int) ([]*cabackups.Backup, error) {
	f.got, f.limit = "listBackups", limit
	if device != nil {
		f.got += " device"
	}
	if org != nil {
		f.got += " org"
	}
	return []*cabackups.Backup{{}}, f.err
}

func (f *fake) StartBackup(_ context.Context, _ access.Caller, _ uuid.UUID, trigger string) (*cabackups.Backup, error) {
	f.got, f.trigger = "startBackup", trigger
	return &cabackups.Backup{}, f.err
}

func (f *fake) ListRestores(context.Context, access.Caller, uuid.UUID) ([]*cabackups.Restore, error) {
	f.got = "listRestores"
	return []*cabackups.Restore{}, f.err
}

func (f *fake) GetBackup(context.Context, access.Caller, uuid.UUID) (*cabackups.Backup, error) {
	f.got = "getBackup"
	return &cabackups.Backup{}, f.err
}

func (f *fake) StartVerify(_ context.Context, _ access.Caller, _ uuid.UUID, kind cabackups.VerifyKind) error {
	f.got, f.kind = "startVerify", kind
	return f.err
}

func (f *fake) CreateDownloadLink(_ context.Context, _ access.Caller, _ uuid.UUID, in cabackups.DownloadRequest) (*cabackups.Link, error) {
	f.got, f.reason, f.approval = "downloadLink", in.Reason, in.Approval
	return &cabackups.Link{}, f.err
}

func (f *fake) OpenDownload(context.Context, string, uuid.UUID, uuid.UUID, audit.Actor) (*cabackups.Download, error) {
	f.got = "openDownload"
	return nil, f.err
}

func (f *fake) ShowPassword(_ context.Context, _ access.Caller, _ uuid.UUID, in cabackups.PasswordRequest) (*keystore.RevealResult, error) {
	f.got, f.reason, f.approval = "password", in.Reason, in.Approval
	if f.err != nil {
		return nil, f.err
	}
	return &keystore.RevealResult{Secret: []byte(f.password)}, nil
}

func (f *fake) DeleteBackup(_ context.Context, _ access.Caller, _ uuid.UUID, reason string) error {
	f.got, f.reason = "deleteBackup", reason
	return f.err
}

func (f *fake) ListApprovals(context.Context, access.Caller, uuid.UUID) ([]cabackups.Approval, error) {
	f.got = "listApprovals"
	return []cabackups.Approval{}, f.err
}

func (f *fake) RequestApproval(_ context.Context, _ access.Caller, _ uuid.UUID, purpose, reason string) (*cabackups.Approval, error) {
	f.got, f.reason = "askApproval "+purpose, reason
	return &cabackups.Approval{}, f.err
}

func (f *fake) DecideApproval(_ context.Context, _ access.Caller, _ uuid.UUID, approve bool) (*cabackups.Approval, error) {
	f.got = "decide no"
	if approve {
		f.got = "decide yes"
	}
	return &cabackups.Approval{}, f.err
}

func (f *fake) PreviewRestore(context.Context, access.Caller, uuid.UUID) (*cabackups.RestorePreview, error) {
	f.got = "previewRestore"
	return &cabackups.RestorePreview{}, f.err
}

func (f *fake) StartRestore(_ context.Context, _ access.Caller, _ uuid.UUID, in cabackups.RestoreInput) (*cabackups.Restore, error) {
	f.got, f.restore = "startRestore", in
	return &cabackups.Restore{}, f.err
}

func (f *fake) GetRestore(context.Context, access.Caller, uuid.UUID) (*cabackups.Restore, error) {
	f.got = "getRestore"
	return &cabackups.Restore{}, f.err
}

// do runs a handler as the router would, without a session: the handler's error becomes the status.
func do(t *testing.T, h func(http.ResponseWriter, *http.Request) error, body string) *httptest.ResponseRecorder {
	t.Helper()
	w := httptest.NewRecorder()
	r := httptest.NewRequest(http.MethodPost, "/x", strings.NewReader(body))
	r.Header.Set("Content-Type", "application/json")
	r.SetPathValue("id", uuid.NewString())
	r.SetPathValue("token", "tok")
	if err := h(w, r); err != nil {
		w.Code = http.StatusUnprocessableEntity
		if e, ok := apperr.As(err); ok {
			w.Header().Set("X-Code", e.Code)
		}
	}
	return w
}

func TestEveryRouteCallsTheServiceAndAnswersItsStatus(t *testing.T) {
	f := &fake{}
	a := New(f)
	for _, c := range []struct {
		name string
		h    func(http.ResponseWriter, *http.Request) error
		body string
		want int
		got  string
	}{
		{"get policy", a.getPolicy, "", 200, "getPolicy"},
		{"set policy", a.setPolicy, `{"caName":"Root","enabled":true,"keepCount":7,"confirm":"x"}`, 200, "setPolicy"},
		{"list for a computer", a.listForDevice, "", 200, "listBackups device"},
		{"list for an organization", a.listForOrg, "", 200, "listBackups org"},
		{"back up", a.backUp, "", 202, "startBackup"},
		{"list restores", a.listRestores, "", 200, "listRestores"},
		{"get", a.get, "", 200, "getBackup"},
		{"verify", a.verify, `{"kind":"structure"}`, 202, "startVerify"},
		{"delete", a.remove, `{"reason":"old"}`, 204, "deleteBackup"},
		{"list approvals", a.listApprovals, "", 200, "listApprovals"},
		{"ask for an approval", a.askApproval, `{"purpose":"download","reason":"r"}`, 201, "askApproval download"},
		{"approve", a.decide, `{"approve":true}`, 200, "decide yes"},
		{"deny", a.decide, `{"approve":false}`, 200, "decide no"},
		{"restore preview", a.previewRestore, "", 200, "previewRestore"},
		{"restore", a.restore, `{"confirmComputer":"ca1","confirmCa":"Root"}`, 202, "startRestore"},
		{"get restore", a.getRestore, "", 200, "getRestore"},
	} {
		w := do(t, c.h, c.body)
		if w.Code != c.want || f.got != c.got {
			t.Errorf("%s: status %d (want %d), service call %q (want %q)", c.name, w.Code, c.want, f.got, c.got)
		}
	}
	if f.trigger != cabackups.TriggerManual {
		t.Errorf("a backup from the console is %q", f.trigger)
	}
	if f.limit != 500 {
		t.Errorf("the organization's list is limited to %d", f.limit)
	}
	if f.restore.ConfirmComputer != "ca1" || f.restore.ConfirmCA != "Root" {
		t.Errorf("the restore's typed names were not passed on: %+v", f.restore)
	}
	if f.policy.CAName != "Root" || f.policy.KeepCount != 7 || f.policy.Confirm != "x" {
		t.Errorf("the policy was not passed on: %+v", f.policy)
	}
	if f.kind != cabackups.VerifyKind("structure") {
		t.Errorf("the verify kind: %q", f.kind)
	}
}

func TestAServiceErrorIsReturnedAndNothingIsWritten(t *testing.T) {
	f := &fake{err: apperr.Forbidden()}
	a := New(f)
	for name, h := range map[string]func(http.ResponseWriter, *http.Request) error{
		"get policy": a.getPolicy, "list": a.listForDevice, "back up": a.backUp, "restore preview": a.previewRestore, "get restore": a.getRestore,
	} {
		w := do(t, h, "")
		if w.Code != http.StatusUnprocessableEntity || w.Body.Len() != 0 {
			t.Errorf("%s: %d %q", name, w.Code, w.Body.String())
		}
	}
	for name, h := range map[string]func(http.ResponseWriter, *http.Request) error{
		"restore": a.restore, "verify": a.verify, "delete": a.remove, "password": a.password,
	} {
		if w := do(t, h, `{}`); w.Code != http.StatusUnprocessableEntity || w.Body.Len() != 0 {
			t.Errorf("%s: %d %q", name, w.Code, w.Body.String())
		}
	}
}

func TestABadIDOrBodyIsRefusedBeforeTheService(t *testing.T) {
	f := &fake{}
	a := New(f)
	w := httptest.NewRecorder()
	r := httptest.NewRequest(http.MethodPost, "/x", strings.NewReader(`{}`))
	r.SetPathValue("id", "not-a-uuid")
	if err := a.restore(w, r); err == nil || f.got != "" {
		t.Errorf("a bad ID reached the service: %v %q", err, f.got)
	}
	if w := do(t, a.restore, `{"confirmComputer":`); w.Code != http.StatusUnprocessableEntity || f.got != "" {
		t.Errorf("a broken body reached the service: %d %q", w.Code, f.got)
	}
}

func TestThePasswordIsAnsweredOnceWithNoStore(t *testing.T) {
	f := &fake{password: "p@ss <word>"}
	a := New(f)
	w := do(t, a.password, `{"reason":"restore test"}`)
	if w.Code != 200 || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("status %d, cache %q", w.Code, w.Header().Get("Cache-Control"))
	}
	var got map[string]string
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil || got["password"] != "p@ss <word>" || f.reason != "restore test" {
		t.Errorf("body %q, reason %q", w.Body.String(), f.reason)
	}
}

func TestALinkAndADownloadNeedASignedInSession(t *testing.T) {
	f := &fake{}
	a := New(f)
	// No identity: an API key or an anonymous request gets no link and no file, and the service is never asked.
	if w := do(t, a.downloadLink, `{"reason":"r"}`); w.Code != http.StatusUnprocessableEntity || w.Header().Get("X-Code") == "" || f.got != "" {
		t.Errorf("link without a session: %d %q", w.Code, f.got)
	}
	if w := do(t, a.download, ""); w.Code != http.StatusUnprocessableEntity || f.got != "" {
		t.Errorf("download without a session: %d %q", w.Code, f.got)
	}
}

func TestRegisterMountsEveryRouteBehindASignedInSession(t *testing.T) {
	mux := http.NewServeMux()
	New(&fake{}).Register(mux)
	for _, p := range []struct{ method, path string }{
		{"GET", "/api/v1/devices/" + uuid.NewString() + "/ca-backups/policy"},
		{"POST", "/api/v1/devices/" + uuid.NewString() + "/ca-backups"},
		{"GET", "/api/v1/organizations/" + uuid.NewString() + "/ca-backups"},
		{"POST", "/api/v1/ca-backups/" + uuid.NewString() + "/restore"},
		{"GET", "/api/v1/ca-backup-downloads/abc"},
		{"POST", "/api/v1/ca-backups/" + uuid.NewString() + "/password"},
	} {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(p.method, p.path, nil))
		if w.Code != http.StatusUnauthorized && w.Code != http.StatusForbidden {
			t.Errorf("%s %s without a session: %d", p.method, p.path, w.Code)
		}
	}
	_ = httpapi.RequireActive
}
