package client

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
	"github.com/paulmataruso/easyrmm/internal/qaticket"
)

func qaClient(t *testing.T, srv *httptest.Server) *Client {
	t.Helper()
	c, err := New(Options{Server: srv.URL, Version: "test"})
	if err != nil {
		t.Fatal(err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("dev-1", key)
	return c
}

// The runner's engine calls are signed and carry what the server stores.
func TestEngineCallsAreSignedAndCarryTheirFields(t *testing.T) {
	var mu sync.Mutex
	got := map[string]string{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		mu.Lock()
		got[r.URL.Path] = string(b)
		mu.Unlock()
		if r.Header.Get("Authorization") == "" {
			http.Error(w, "unsigned", http.StatusUnauthorized)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()
	c := qaClient(t, srv)
	ctx := context.Background()
	if err := c.QAEngine(ctx, QAEngineSteps{DirectStartedMs: 120, DirectFirstFrameMs: 700}); err != nil {
		t.Fatal(err)
	}
	if err := c.QAFallback(ctx, "direct could not start"); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	var steps QAEngineSteps
	if err := json.Unmarshal([]byte(got[qaticket.PathEngine]), &steps); err != nil || steps.DirectStartedMs != 120 || steps.DirectFirstFrameMs != 700 {
		t.Fatalf("engine body %q", got[qaticket.PathEngine])
	}
	if got[qaticket.PathFallback] != `{"reason":"direct could not start"}` {
		t.Fatalf("fallback body %q", got[qaticket.PathFallback])
	}
}

func TestEngineCallsReportTheServersRefusal(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { http.Error(w, "no", http.StatusConflict) }))
	defer srv.Close()
	c := qaClient(t, srv)
	if err := c.QAEngine(context.Background(), QAEngineSteps{}); err == nil {
		t.Fatal("a refused call was taken as done")
	}
	if err := c.QAFallback(context.Background(), "x"); err == nil {
		t.Fatal("a refused call was taken as done")
	}
}

// The runner's stream is a signed upgrade with the Direct subprotocol; a server
// that does not accept the subprotocol is refused rather than misread.
func TestQADirectOpensTheSignedStream(t *testing.T) {
	var signed bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		signed = r.Header.Get("Authorization") != ""
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{qadirect.Subprotocol}})
		if err != nil {
			return
		}
		_ = ws.Write(r.Context(), websocket.MessageBinary, []byte{qadirect.TypeViewer, '{', '}'})
		// What the technician sends is larger than a control message: a file
		// chunk and a clipboard text must get through the runner's read limit.
		_ = ws.Write(r.Context(), websocket.MessageBinary, qadirect.EncodeFile(qadirect.FileChunk, 1, make([]byte, qadirect.MaxChunk)))
		_ = ws.Write(r.Context(), websocket.MessageBinary, append([]byte{qadirect.TypeClipSet}, make([]byte, qadirect.MaxClip)...))
		_ = ws.Close(websocket.StatusNormalClosure, "")
	}))
	defer srv.Close()
	c := qaClient(t, srv)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	ws, err := c.QADirect(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ws.CloseNow() }()
	if _, msg, err := ws.Read(ctx); err != nil || msg[0] != qadirect.TypeViewer {
		t.Fatalf("%v %v", msg, err)
	}
	if _, msg, err := ws.Read(ctx); err != nil || msg[0] != qadirect.TypeFile || len(msg) != 6+qadirect.MaxChunk {
		t.Fatalf("a file chunk did not arrive: %d bytes, %v", len(msg), err)
	}
	if _, msg, err := ws.Read(ctx); err != nil || msg[0] != qadirect.TypeClipSet || len(msg) != 1+qadirect.MaxClip {
		t.Fatalf("a clipboard text did not arrive: %d bytes, %v", len(msg), err)
	}
	if !signed {
		t.Fatal("the upgrade was not signed")
	}

	plain := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, nil) // offers no subprotocol
		if err == nil {
			_ = ws.CloseNow()
		}
	}))
	defer plain.Close()
	if _, err := qaClient(t, plain).QADirect(ctx); err == nil {
		t.Fatal("a server without the subprotocol was accepted")
	}
	// A refusal before the upgrade is the server's error.
	gone := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { http.Error(w, "no", http.StatusConflict) }))
	defer gone.Close()
	if _, err := qaClient(t, gone).QADirect(ctx); err == nil {
		t.Fatal("a refused upgrade was accepted")
	}
}
