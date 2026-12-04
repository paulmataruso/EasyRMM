package host

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

// recordingRunner answers docker compose config with a deployment that runs
// the server and the log store, records every call, and fails the log store's
// start.
type recordingRunner struct{ calls []string }

func (r *recordingRunner) Run(_ context.Context, _ string, _ []byte, args ...string) ([]byte, error) {
	call := strings.Join(args, " ")
	r.calls = append(r.calls, call)
	switch {
	case call == "compose config --format json":
		return []byte(`{"services":{"server":{"restart":"unless-stopped"},"logs-postgres":{"restart":"unless-stopped"}}}`), nil
	case strings.HasPrefix(call, "compose up") && strings.HasSuffix(call, " logs-postgres") && strings.Contains(call, "--no-deps"):
		return nil, errors.New("the store cannot start")
	}
	return nil, nil
}

// The log store (ADR-0060) is a service of every deployment, so the held
// start starts it without waiting for it: a store that does not come up
// must never fail a start, which would roll an upgrade back.
func TestStartDoesNotWaitForTheLogStore(t *testing.T) {
	r := &recordingRunner{}
	if err := (Docker{R: r}).Start(context.Background(), t.TempDir(), time.Minute); err != nil {
		t.Fatalf("a log store that does not start failed the start: %v", err)
	}
	var started, waited bool
	for _, c := range r.calls {
		if !strings.HasPrefix(c, "compose up") {
			continue
		}
		if strings.Contains(c, "--wait") {
			waited = true
			if strings.Contains(c, "logs-postgres") {
				t.Errorf("the start waits for the log store: %s", c)
			}
			if !strings.HasSuffix(c, " server") {
				t.Errorf("the start does not wait for the server: %s", c)
			}
		} else if strings.HasSuffix(c, " logs-postgres") {
			started = true
		}
	}
	if !started || !waited {
		t.Errorf("the log store was not started, or the server not waited for: %v", r.calls)
	}
}
