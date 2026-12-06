package client

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// The relay stream is a signed upgrade on the session's path with the relay subprotocol; the one-time token is a header and
// never part of the URL; a server that does not accept the subprotocol is refused.
func TestHVRelayStreamCarriesTheTokenInAHeader(t *testing.T) {
	const session = "11111111-2222-4333-8444-555555555555"
	var path, rawQuery, token, auth string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path, rawQuery, token, auth = r.URL.Path, r.URL.RawQuery, r.Header.Get(hvaccess.AgentTokenHeader), r.Header.Get("Authorization")
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{hvaccess.SubprotocolAgent}})
		if err != nil {
			return
		}
		_ = ws.Write(r.Context(), websocket.MessageBinary, make([]byte, 64<<10))
		_ = ws.Close(websocket.StatusNormalClosure, "")
	}))
	defer srv.Close()
	c := qaClient(t, srv)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	ws, err := c.HVRelayStream(ctx, session, []byte("one-time-token"))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ws.CloseNow() }()
	if _, msg, err := ws.Read(ctx); err != nil || len(msg) != 64<<10 {
		t.Fatalf("%d %v", len(msg), err)
	}
	if path != "/api/agent/v1/hyperv/relay/"+session || rawQuery != "" || token != "one-time-token" || auth == "" || strings.Contains(path+rawQuery, "one-time") {
		t.Fatalf("path %q query %q token %q signed %v", path, rawQuery, token, auth != "")
	}
	if c.ServerHost() == "" {
		t.Fatal("no server host")
	}
	plain := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if ws, err := websocket.Accept(w, r, nil); err == nil {
			_ = ws.CloseNow()
		}
	}))
	defer plain.Close()
	if _, err := qaClient(t, plain).HVRelayStream(ctx, session, []byte("t")); err == nil {
		t.Fatal("a server without the subprotocol was accepted")
	}
}
