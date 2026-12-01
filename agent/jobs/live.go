package jobs

import (
	"context"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// liveTail keeps the last agentproto.LiveTail bytes of a running script's
// combined stdout and stderr and where the output ends (ADR-0064).
type liveTail struct {
	mu    sync.Mutex
	buf   []byte
	total int64
}

// Write never fails, so live output never blocks or kills a script.
func (l *liveTail) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	n := len(p)
	l.total += int64(n)
	l.buf = append(l.buf, p...)
	if extra := len(l.buf) - agentproto.LiveTail; extra > 0 {
		l.buf = append(l.buf[:0], l.buf[extra:]...)
	}
	return n, nil
}

// snapshot returns the tail as UTF-8 without NUL, not starting inside a
// character, and where the output ends.
func (l *liveTail) snapshot() (int64, string) {
	l.mu.Lock()
	b := append([]byte(nil), l.buf...)
	pos := l.total
	l.mu.Unlock()
	for i := 0; i < utf8.UTFMax-1 && len(b) > 0 && !utf8.RuneStart(b[0]); i++ {
		b = b[1:]
	}
	return pos, strings.ReplaceAll(strings.ToValidUTF8(decodeOutput(b), "�"), "\x00", "")
}

type liveKey struct{}

// withLive makes Execute copy the script's output to l.
func withLive(ctx context.Context, l *liveTail) context.Context {
	return context.WithValue(ctx, liveKey{}, l)
}

func liveFrom(ctx context.Context) *liveTail {
	l, _ := ctx.Value(liveKey{}).(*liveTail)
	return l
}

// stream posts l's tail every agentproto.LiveEvery while it changes, until
// ctx ends. A post that fails is dropped: the next one carries the newer
// tail, and the result still carries the output.
func (w *Worker) stream(ctx context.Context, runID string, l *liveTail) {
	t := time.NewTicker(agentproto.LiveEvery)
	defer t.Stop()
	var sent int64 = -1
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		pos, tail := l.snapshot()
		if pos == sent {
			continue
		}
		if err := w.Client.LiveOutput(ctx, runID, agentproto.LiveOutputRequest{Position: pos, Tail: tail}); err != nil {
			w.Log.Debug("posting live output failed", "error", err, "run_id", runID)
			continue
		}
		sent = pos
	}
}

type fullOutputKey struct{}

// withFullOutput makes Execute keep a script's output as a server of
// protocol level 4 stores it (ADR-0064, "Full output"). Without it, as for
// an older server, Execute keeps what that server keeps.
func withFullOutput(ctx context.Context) context.Context {
	return context.WithValue(ctx, fullOutputKey{}, true)
}

func fullOutputFrom(ctx context.Context) bool {
	full, _ := ctx.Value(fullOutputKey{}).(bool)
	return full
}
