package main

import (
	"errors"
	"fmt"
	"testing"

	"github.com/paulmataruso/easyrmm/agent/client"
)

// The small error types the agent's commands answer with: a server that
// answered 404, an exit status passed on silently, and an answer that will
// not change while the enrollment file does not.
func TestCommandErrorTypes(t *testing.T) {
	if !is404(fmt.Errorf("asking: %w", &client.Error{Status: 404})) {
		t.Error("a wrapped 404 is not one")
	}
	if is404(&client.Error{Status: 500}) || is404(errors.New("no answer")) || is404(nil) {
		t.Error("something that is not a 404 is one")
	}
	if got := (exitError{code: 3}).Error(); got != "exit status 3" {
		t.Errorf("exit error %q", got)
	}
	inner := errors.New("refused")
	p := permanent{error: inner}
	if !errors.Is(p, inner) || !errors.Is(p.Unwrap(), inner) {
		t.Error("a permanent answer does not unwrap")
	}
}
