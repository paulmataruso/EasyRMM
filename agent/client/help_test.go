package client

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestHelpCalls(t *testing.T) {
	var refuse bool
	var asked []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.Method+" "+r.URL.Path)
		switch {
		case refuse:
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = io.WriteString(w, `{"error":{"code":"help_too_many","message":"Wait a few minutes."}}`)
		case r.URL.Path == agentproto.PathHelpState:
			_, _ = io.WriteString(w, `{"enabled":true,"label":"Get help"}`)
		case r.URL.Path == agentproto.PathHelpRequests:
			_, _ = io.WriteString(w, `{"reference":"H-1"}`)
		default:
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer srv.Close()
	c, err := New(Options{Server: srv.URL, Version: "9.9"})
	if err != nil {
		t.Fatal(err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("dev-1", key)
	ctx := context.Background()

	if st, err := c.HelpState(ctx); err != nil || !st.Enabled || st.Label != "Get help" {
		t.Fatalf("state = %+v, %v", st, err)
	}
	if out, err := c.HelpSubmit(ctx, agentproto.HelpSubmit{ID: "x"}); err != nil || out.Reference != "H-1" {
		t.Fatalf("submit = %+v, %v", out, err)
	}
	if err := c.HelpAnswer(ctx, agentproto.HelpConnectAnswer{ID: "y"}); err != nil {
		t.Fatal(err)
	}
	if len(asked) != 3 || asked[2] != "POST "+agentproto.PathHelpConnect {
		t.Fatalf("asked %v", asked)
	}

	refuse = true
	_, errState := c.HelpState(ctx)
	_, errSubmit := c.HelpSubmit(ctx, agentproto.HelpSubmit{})
	errAnswer := c.HelpAnswer(ctx, agentproto.HelpConnectAnswer{})
	for _, err := range []error{errState, errSubmit, errAnswer} {
		if Code(err) != "help_too_many" {
			t.Errorf("%v", err)
		}
	}
	// Only Get help's own refusals are sentences for the person.
	if said := (&Error{Code: "help_too_many", Message: "Wait."}).Said(); said != "Wait." {
		t.Errorf("said %q", said)
	}
	if said := (&Error{Code: "internal", Message: "boom"}).Said(); said != "" {
		t.Errorf("said %q", said)
	}
}
