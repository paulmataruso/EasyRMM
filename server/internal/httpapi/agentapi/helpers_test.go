package agentapi

import (
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
)

func TestSafeInScript(t *testing.T) {
	for _, ok := range []string{"hello-world_1.2.3", "amd64", "v0.6.0"} {
		if !safeInScript(ok) {
			t.Errorf("safeInScript(%q) = false", ok)
		}
	}
	for _, bad := range []string{"x'y", `x"y`, "x$y", "x`y", "x\\y", "tab\there", "new\nline", ""} {
		if bad != "" && safeInScript(bad) {
			t.Errorf("safeInScript(%q) = true", bad)
		}
	}
	if !safeInScript("") {
		t.Error("empty string should be safe")
	}
}

func TestMapQA(t *testing.T) {
	if !errors.Is(mapQA(quickassist.ErrTicket), errQATicket) {
		t.Error("ErrTicket")
	}
	if !errors.Is(mapQA(quickassist.ErrRateLimited), errRateLimited) {
		t.Error("ErrRateLimited")
	}
	other := errors.New("other")
	if !errors.Is(mapQA(other), other) {
		t.Error("passthrough")
	}
}

func TestMapError(t *testing.T) {
	if !errors.Is(mapError(agents.ErrTokenInvalid), errTokenInvalid) {
		t.Error("ErrTokenInvalid")
	}
	if !errors.Is(mapError(agents.ErrClockSkew), errClockSkew) {
		t.Error("ErrClockSkew")
	}
	other := errors.New("other")
	if !errors.Is(mapError(other), other) {
		t.Error("passthrough")
	}
}

func TestDecodeRejectsWrongContentType(t *testing.T) {
	r := httptest.NewRequest("POST", "/", strings.NewReader(`{}`))
	r.Header.Set("Content-Type", "text/plain")
	var dst struct{}
	err := decode(r, []byte(`{}`), &dst)
	var he *httpapi.Error
	if !errors.As(err, &he) || he.Status != http.StatusUnsupportedMediaType {
		t.Errorf("err = %v", err)
	}
}

func TestDecodeRejectsInvalidJSON(t *testing.T) {
	r := httptest.NewRequest("POST", "/", strings.NewReader(`not-json`))
	r.Header.Set("Content-Type", "application/json")
	var dst struct{}
	err := decode(r, []byte(`not-json`), &dst)
	if err == nil {
		t.Error("expected error")
	}
}

func TestDecodeAcceptsValidJSON(t *testing.T) {
	r := httptest.NewRequest("POST", "/", strings.NewReader(`{"name":"a"}`))
	r.Header.Set("Content-Type", "application/json")
	var dst struct{ Name string }
	err := decode(r, []byte(`{"name":"a"}`), &dst)
	if err != nil {
		t.Fatal(err)
	}
	if dst.Name != "a" {
		t.Errorf("name = %q", dst.Name)
	}
}

func TestEOFReader(t *testing.T) {
	inner := io.NopCloser(strings.NewReader("hello"))
	e := &eofReader{ReadCloser: inner}
	buf := make([]byte, 10)
	n, _ := e.Read(buf)
	if n != 5 || string(buf[:n]) != "hello" {
		t.Errorf("first read: %d %q", n, buf[:n])
	}
	if e.ended {
		t.Error("not ended yet")
	}
	_, err := e.Read(buf)
	if !errors.Is(err, io.EOF) || !e.ended {
		t.Errorf("second read: %v ended=%v", err, e.ended)
	}
}
