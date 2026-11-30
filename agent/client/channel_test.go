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
	"testing"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestDialChannelRequiresIdentity(t *testing.T) {
	c, err := New(Options{Server: "https://example.com", Version: "t"})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := c.DialChannel(context.Background()); err == nil || err.Error() != "the agent is not enrolled" {
		t.Errorf("err = %v", err)
	}
}

func TestDialChannelRejectsNon101(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Retry-After", "30")
		w.WriteHeader(http.StatusTooManyRequests)
		_ = json.NewEncoder(w).Encode(map[string]any{"error": map[string]string{"code": "rate_limited", "message": "slow down"}})
	}))
	t.Cleanup(srv.Close)
	c, err := New(Options{Server: srv.URL, Version: "t"})
	if err != nil {
		t.Fatal(err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("d1", key)
	_, _, err = c.DialChannel(context.Background())
	if err == nil {
		t.Fatal("expected error")
	}
	var e *Error
	if !errors.As(err, &e) {
		t.Fatalf("err type = %T: %v", err, err)
	}
	if e.Code != "rate_limited" || e.RetryAfter.Seconds() != 30 {
		t.Errorf("error = %+v", e)
	}
}

func TestDialChannelRejectsBadSubprotocol(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{
			Subprotocols: []string{"wrong"},
		})
		if err != nil {
			return
		}
		_ = ws.CloseNow()
	}))
	t.Cleanup(srv.Close)
	c, err := New(Options{Server: srv.URL, Version: "t"})
	if err != nil {
		t.Fatal(err)
	}
	_, key2, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("d1", key2)
	_, _, err = c.DialChannel(context.Background())
	if err == nil {
		t.Fatal("expected subprotocol error")
	}
}

func TestDialChannelSuccess(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{
			Subprotocols: []string{agentproto.ChannelSubprotocol},
		})
		if err != nil {
			return
		}
		_ = ws.Close(websocket.StatusNormalClosure, "done")
	}))
	t.Cleanup(srv.Close)
	c, err := New(Options{Server: srv.URL, Version: "t"})
	if err != nil {
		t.Fatal(err)
	}
	_, key3, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("d1", key3)
	ws, nonce, err := c.DialChannel(context.Background())
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	if nonce == "" {
		t.Error("nonce is empty")
	}
	_, _, err = ws.Read(context.Background())
	if websocket.CloseStatus(err) != websocket.StatusNormalClosure {
		t.Errorf("unexpected close: %v", err)
	}
}

func TestCollectedLogs(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		_ = b
		_, _ = io.WriteString(w, `{"drop":false}`)
	}))
	t.Cleanup(srv.Close)
	c, err := New(Options{Server: srv.URL, Version: "t"})
	if err != nil {
		t.Fatal(err)
	}
	_, key4, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("d1", key4)
	ack, err := c.CollectedLogs(context.Background(), agentproto.CollectedBatch{})
	if err != nil {
		t.Fatal(err)
	}
	if ack.Seq != 0 {
		t.Errorf("seq = %d", ack.Seq)
	}
}
