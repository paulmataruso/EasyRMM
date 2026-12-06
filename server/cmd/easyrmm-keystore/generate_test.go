package main

import (
	"bufio"
	"bytes"
	"io"
	"regexp"
	"strings"
	"sync"
	"testing"
)

var sixWords = regexp.MustCompile(`(?m)^\s+([a-z]+(?:-[a-z]+){5,})$`) // a word list entry may itself hold a hyphen ("yo-yo")

// TestGeneratedPassphraseIsShownAndTypedBack: --generate shows six words once
// and accepts only those words typed back.
func TestGeneratedPassphraseIsShownAndTypedBack(t *testing.T) {
	var out bytes.Buffer
	h := &host{in: bufio.NewReader(strings.NewReader("not those words\n")), out: &out, errOut: io.Discard}
	if _, err := h.newPassphrase(true); err == nil || !strings.Contains(err.Error(), "not the passphrase") {
		t.Fatalf("a wrong retype: %v", err)
	}
	shown := sixWords.FindStringSubmatch(out.String())
	if shown == nil {
		t.Fatalf("six words were not shown: %q", out.String())
	}

	// The right words, typed back through a pipe that waits for them to be shown.
	pr, pw := io.Pipe()
	var shownOut syncBuffer
	h = &host{in: bufio.NewReader(pr), out: &shownOut, errOut: io.Discard}
	go func() {
		for {
			if m := sixWords.FindStringSubmatch(shownOut.String()); m != nil {
				_, _ = pw.Write([]byte(m[1] + "\n"))
				return
			}
		}
	}()
	got, err := h.newPassphrase(true)
	if err != nil || len(got) < 16 || string(got) == shown[1] {
		t.Fatalf("typed back: %q %v", got, err)
	}
}

// syncBuffer is a buffer two goroutines may use.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func TestRestoreVersionsFlag(t *testing.T) {
	startKeystore(t)
	if _, _, err := hostCmd(t, "", "restore", "--versions", "one"); err == nil || !strings.Contains(err.Error(), "not a KEK version") {
		t.Errorf("a bad --versions: %v", err)
	}
}
