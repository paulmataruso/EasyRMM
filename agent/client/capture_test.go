package client

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// TestCaptureCalls checks what the agent sends for a packet capture (ADR-0110): each call is signed, the chunk's body is the
// gzip bytes as they are, and its offset is in the signed target.
func TestCaptureCalls(t *testing.T) {
	type seen struct{ method, target, auth, body string }
	var calls []seen
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		calls = append(calls, seen{r.Method, r.URL.RequestURI(), r.Header.Get("Authorization"), string(b)})
		switch {
		case strings.HasSuffix(r.URL.Path, "/done") && strings.Contains(string(b), "boom"):
			w.WriteHeader(http.StatusConflict)
			_, _ = w.Write([]byte(`{"error":{"code":"capture_closed","message":"closed"}}`))
		case r.Method == http.MethodGet:
			_ = json.NewEncoder(w).Encode(agentproto.CaptureStatus{State: "running", Received: 42})
		default:
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	t.Cleanup(srv.Close)
	c, err := New(Options{Server: srv.URL, Version: "9.9"})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	id := "6f1f3d0e-6f7e-4b0e-9a56-0123456789ab"
	if _, err := c.CaptureStatus(ctx, id); err == nil || !strings.Contains(err.Error(), "not enrolled") {
		t.Fatalf("a call before enrollment: %v", err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("d1", key)

	st, err := c.CaptureStatus(ctx, id)
	if err != nil || st.State != "running" || st.Received != 42 {
		t.Fatalf("%+v %v", st, err)
	}
	if err := c.CaptureChunk(ctx, id, 4096, []byte("\x1f\x8bgzip")); err != nil {
		t.Fatal(err)
	}
	if err := c.CaptureDone(ctx, id, agentproto.CaptureDone{Size: 9, SHA256: "ab", Packets: 3}); err != nil {
		t.Fatal(err)
	}
	if len(calls) != 3 {
		t.Fatalf("%d calls", len(calls))
	}
	for _, s := range calls {
		if !strings.HasPrefix(s.auth, "EasyRMM-Agent ") {
			t.Errorf("%s %s was not signed: %q", s.method, s.target, s.auth)
		}
	}
	if calls[0].method != http.MethodGet || calls[0].target != "/api/agent/v1/captures/"+id {
		t.Errorf("status: %+v", calls[0])
	}
	if calls[1].method != http.MethodPost || calls[1].target != "/api/agent/v1/captures/"+id+"/data?offset=4096" || calls[1].body != "\x1f\x8bgzip" {
		t.Errorf("chunk: %+v", calls[1])
	}
	if calls[2].target != "/api/agent/v1/captures/"+id+"/done" || !strings.Contains(calls[2].body, `"size":9`) || !strings.Contains(calls[2].body, `"packets":3`) {
		t.Errorf("done: %+v", calls[2])
	}
	// A refusal reaches the caller with the server's code.
	err = c.CaptureDone(ctx, id, agentproto.CaptureDone{Error: "boom"})
	var refused *Error
	if !errors.As(err, &refused) || refused.Code != "capture_closed" {
		t.Fatalf("a refusal: %v", err)
	}
}
