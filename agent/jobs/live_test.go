package jobs

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestLiveTailKeepsLastBytesAndPosition(t *testing.T) {
	l := &liveTail{}
	_, _ = l.Write([]byte("hello "))
	_, _ = l.Write([]byte("world"))
	if pos, tail := l.snapshot(); pos != 11 || tail != "hello world" {
		t.Fatalf("snapshot = %d %q", pos, tail)
	}
	big := strings.Repeat("x", agentproto.LiveTail+100)
	_, _ = l.Write([]byte(big))
	pos, tail := l.snapshot()
	if pos != int64(11+len(big)) || len(tail) != agentproto.LiveTail {
		t.Fatalf("after big write: pos %d, tail %d bytes", pos, len(tail))
	}
}

func TestLiveTailDoesNotStartInsideACharacter(t *testing.T) {
	l := &liveTail{}
	_, _ = l.Write([]byte(strings.Repeat("é", agentproto.LiveTail))) // 2 bytes each: the cut lands mid-character
	if _, tail := l.snapshot(); strings.Contains(tail, "�") {
		t.Fatal("the tail starts with a broken character")
	}
}
