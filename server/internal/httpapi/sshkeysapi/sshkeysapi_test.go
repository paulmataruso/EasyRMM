package sshkeysapi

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
	"github.com/paulmataruso/easyrmm/server/internal/sshkeys"
)

// secret is a stand-in private key whose text a handler must not leak
// anywhere but into the body the person asked for.
const secret = "-----BEGIN OPENSSH PRIVATE KEY-----\nline <one> & \"two\"\n-----END OPENSSH PRIVATE KEY-----\n"

type fake struct {
	got    string
	reveal sshkeys.RevealInput
	err    error
}

func (f *fake) List(context.Context, access.Caller, uuid.UUID) ([]sshkeys.Key, error) {
	f.got = "list"
	return []sshkeys.Key{{Name: "a", Fingerprint: "SHA256:x", HasPrivate: true}}, f.err
}

func (f *fake) Generate(_ context.Context, _ access.Caller, _ uuid.UUID, in sshkeys.GenerateInput) (*sshkeys.Key, error) {
	f.got = "generate " + in.Name
	return &sshkeys.Key{Name: in.Name}, f.err
}

func (f *fake) Import(_ context.Context, _ access.Caller, _ uuid.UUID, in sshkeys.ImportInput) (*sshkeys.Key, error) {
	f.got = "import " + in.Name
	return &sshkeys.Key{Name: in.Name}, f.err
}

func (f *fake) Rename(_ context.Context, _ access.Caller, _ uuid.UUID, name string) (*sshkeys.Key, error) {
	f.got = "rename " + name
	return &sshkeys.Key{Name: name}, f.err
}

func (f *fake) Delete(_ context.Context, _ access.Caller, _ uuid.UUID, confirm string) error {
	f.got = "delete " + confirm
	return f.err
}

func (f *fake) Reveal(_ context.Context, _ access.Caller, _ uuid.UUID, in sshkeys.RevealInput) (*sshkeys.Revealed, error) {
	f.reveal = in
	if f.err != nil {
		return nil, f.err
	}
	return &sshkeys.Revealed{Secret: []byte(secret), Filename: "id_ed25519"}, nil
}

func (f *fake) Deploy(_ context.Context, _ access.Caller, _ uuid.UUID, in sshkeys.DeployInput) (uuid.UUID, error) {
	f.got = "deploy " + in.LinuxUser
	return uuid.MustParse("11111111-1111-1111-1111-111111111111"), f.err
}

func call(t *testing.T, h func(http.ResponseWriter, *http.Request) error, body string) *httptest.ResponseRecorder {
	t.Helper()
	w := httptest.NewRecorder()
	r := httptest.NewRequest(http.MethodPost, "/x", strings.NewReader(body))
	r.Header.Set("Content-Type", "application/json")
	r.SetPathValue("id", uuid.NewString())
	if err := h(w, r); err != nil {
		w.Code = http.StatusUnprocessableEntity
		if e, ok := apperr.As(err); ok {
			w.Header().Set("X-Code", e.Code)
		}
	}
	return w
}

func TestRoutesCallTheService(t *testing.T) {
	f := &fake{}
	a := New(f)
	for _, c := range []struct {
		h    func(http.ResponseWriter, *http.Request) error
		body string
		want int
		got  string
	}{
		{a.list, "", 200, "list"},
		{a.generate, `{"name":"k","type":"rsa"}`, 201, "generate k"},
		{a.importKey, `{"name":"i","publicKey":"x"}`, 201, "import i"},
		{a.rename, `{"name":"n"}`, 200, "rename n"},
		{a.remove, `{"confirm":"n"}`, 204, "delete n"},
		{a.deploy, `{"deviceId":"` + uuid.NewString() + `","linuxUser":"admin"}`, 202, "deploy admin"},
	} {
		if w := call(t, c.h, c.body); w.Code != c.want || f.got != c.got {
			t.Errorf("%s: %d %q", c.got, w.Code, f.got)
		}
	}
	if w := call(t, a.list, ""); w.Header().Get("Cache-Control") != "no-store" {
		t.Error("the list can be cached")
	}
	// Bad bodies and unknown IDs are refused before the service.
	f.got = ""
	if w := call(t, a.generate, `{"name":`); w.Code == 201 || f.got != "" {
		t.Errorf("a broken body: %d", w.Code)
	}
	w := httptest.NewRecorder()
	r := httptest.NewRequest(http.MethodPost, "/x", strings.NewReader("{}"))
	r.SetPathValue("id", "nope")
	if err := a.rename(w, r); err == nil || f.got != "" {
		t.Errorf("a bad ID: %v", err)
	}
	// Errors come back as the service made them.
	f.err = apperr.Conflict("duplicate_key", "x")
	if w := call(t, a.generate, `{"name":"k"}`); w.Header().Get("X-Code") != "duplicate_key" {
		t.Error("the service's error was lost")
	}
}

func TestRevealAnswers(t *testing.T) {
	f := &fake{}
	a := New(f)
	w := call(t, a.reveal(false), `{"reason":"r","confirm":"n"}`)
	if w.Code != 200 || f.reveal.Download || f.reveal.Reason != "r" || f.reveal.Confirm != "n" {
		t.Fatalf("show: %d %+v", w.Code, f.reveal)
	}
	var out struct {
		PrivateKey string `json:"privateKey"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil || out.PrivateKey != secret {
		t.Fatalf("the shown key: %v %q", err, out.PrivateKey)
	}
	if strings.ContainsAny(strings.TrimSuffix(w.Body.String(), "\n"), "<>&") {
		t.Error("markup characters were not escaped")
	}
	for _, h := range []string{"Cache-Control", "Pragma"} {
		if w.Header().Get(h) == "" {
			t.Errorf("no %s header on a key", h)
		}
	}

	w = call(t, a.reveal(true), `{"reason":"r","confirm":"n"}`)
	if w.Code != 200 || !f.reveal.Download || w.Body.String() != secret ||
		w.Header().Get("Content-Disposition") != `attachment; filename="id_ed25519"` || w.Header().Get("Content-Type") != "application/octet-stream" {
		t.Fatalf("download: %d %v", w.Code, w.Header())
	}
	if w.Header().Get("Cache-Control") != "no-store" || w.Header().Get("X-Content-Type-Options") != "nosniff" {
		t.Error("a downloaded key can be cached or sniffed")
	}

	f.err = apperr.Forbidden()
	if w := call(t, a.reveal(false), `{}`); w.Code != http.StatusUnprocessableEntity || strings.Contains(w.Body.String(), "PRIVATE") {
		t.Errorf("a refused reveal: %d", w.Code)
	}
}

func TestEveryRouteNeedsASession(t *testing.T) {
	mux := http.NewServeMux()
	New(&fake{}).Register(mux)
	id := uuid.NewString()
	for _, c := range [][2]string{
		{"GET", "/api/v1/organizations/" + id + "/ssh-keys"}, {"POST", "/api/v1/organizations/" + id + "/ssh-keys"},
		{"POST", "/api/v1/organizations/" + id + "/ssh-keys/import"}, {"PATCH", "/api/v1/ssh-keys/" + id},
		{"POST", "/api/v1/ssh-keys/" + id + "/delete"}, {"POST", "/api/v1/ssh-keys/" + id + "/reveal"},
		{"POST", "/api/v1/ssh-keys/" + id + "/download"}, {"POST", "/api/v1/ssh-keys/" + id + "/deploy"},
	} {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(c[0], c[1], strings.NewReader("{}")))
		if w.Code == http.StatusOK || w.Code == http.StatusNotFound || w.Code == http.StatusMethodNotAllowed {
			t.Errorf("%s %s answered %d without a session", c[0], c[1], w.Code)
		}
	}
}

func TestAppendJSONString(t *testing.T) {
	got := string(appendJSONString(nil, []byte("a\"b\\c\n\r\t<>&\x01\x7f")))
	if got != `"a\"b\\c\n\r\t\u003c\u003e\u0026\u0001\u007f"` {
		t.Errorf("%s", got)
	}
}
