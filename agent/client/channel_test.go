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

func TestUploadFileChunkSendsTheChunkRawWithItsFileInTheSignedQuery(t *testing.T) {
	var gotPath, gotQuery string
	var gotBody []byte
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath, gotQuery = r.URL.Path, r.URL.RawQuery
		gotBody, _ = io.ReadAll(r.Body)
		if r.Header.Get("Authorization") == "" {
			t.Error("the request is not signed")
		}
		if r.URL.Query().Get("name") == "refused.zip" {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusConflict)
			_, _ = io.WriteString(w, `{"error":{"code":"storage_full","message":"full"}}`)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	t.Cleanup(srv.Close)
	c, err := New(Options{Server: srv.URL, Version: "t"})
	if err != nil {
		t.Fatal(err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("d1", key)
	if err := c.UploadFileChunk(context.Background(), "run-1", "a b.zip", 2, 3, 2500000, strings.Repeat("ab", 32), []byte("chunk")); err != nil {
		t.Fatal(err)
	}
	if gotPath != "/api/agent/v1/jobs/run-1/files" || string(gotBody) != "chunk" {
		t.Errorf("%s %q", gotPath, gotBody)
	}
	for _, want := range []string{"name=a+b.zip", "index=2", "total=3", "size=2500000", "sha256=" + strings.Repeat("ab", 32)} {
		if !strings.Contains(gotQuery, want) {
			t.Errorf("query %q lacks %q", gotQuery, want)
		}
	}
	err = c.UploadFileChunk(context.Background(), "run-1", "refused.zip", 0, 1, 5, strings.Repeat("0", 64), []byte("x"))
	if Code(err) != "storage_full" {
		t.Errorf("the refusal: %v", err)
	}
}

func TestDownloadInputChunkIsASignedGetOfTheRunsOwnInput(t *testing.T) {
	var gotMethod, gotPath, gotQuery string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotMethod, gotPath, gotQuery = r.Method, r.URL.EscapedPath(), r.URL.RawQuery
		if r.Header.Get("Authorization") == "" {
			t.Error("the request is not signed")
		}
		switch {
		case strings.HasSuffix(r.URL.Path, "/gone.zip"):
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, `{"error":{"code":"run_not_found","message":"no"}}`)
		case strings.HasSuffix(r.URL.Path, "/big.zip"):
			_, _ = w.Write(make([]byte, agentproto.FileChunk+1))
		default:
			_, _ = io.WriteString(w, "chunk-bytes")
		}
	}))
	t.Cleanup(srv.Close)
	c, err := New(Options{Server: srv.URL, Version: "t"})
	if err != nil {
		t.Fatal(err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("d1", key)
	b, err := c.DownloadInputChunk(context.Background(), "run-1", "ca-backup.zip", 3)
	if err != nil || string(b) != "chunk-bytes" {
		t.Fatalf("%q, %v", b, err)
	}
	if gotMethod != http.MethodGet || gotPath != "/api/agent/v1/jobs/run-1/inputs/ca-backup.zip" || gotQuery != "index=3" {
		t.Errorf("%s %s?%s", gotMethod, gotPath, gotQuery)
	}
	if _, err := c.DownloadInputChunk(context.Background(), "run-1", "gone.zip", 0); Code(err) != "run_not_found" {
		t.Errorf("the refusal: %v", err)
	}
	if _, err := c.DownloadInputChunk(context.Background(), "run-1", "big.zip", 0); err == nil {
		t.Error("a chunk over 1 MiB was accepted")
	}
}

// A server that is gone gives no HTTP answer at all: the dial fails with the network's error, over ws and over wss.
func TestDialChannelToAServerThatIsGone(t *testing.T) {
	for _, tls := range []bool{false, true} {
		var srv *httptest.Server
		if tls {
			srv = httptest.NewTLSServer(http.NotFoundHandler())
		} else {
			srv = httptest.NewServer(http.NotFoundHandler())
		}
		url := srv.URL
		srv.Close()
		c, err := New(Options{Server: url, Version: "t"})
		if err != nil {
			t.Fatal(err)
		}
		_, key, _ := ed25519.GenerateKey(rand.Reader)
		c.SetIdentity("d1", key)
		_, _, err = c.DialChannel(context.Background())
		if err == nil {
			t.Fatalf("tls=%v: dialing a closed server succeeded", tls)
		}
		var e *Error
		if errors.As(err, &e) {
			t.Errorf("tls=%v: a closed server gave an HTTP answer: %+v", tls, e)
		}
	}
}
