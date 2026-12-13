package main

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/agent/escrow"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The BitLocker handlers take exactly their parameters, and an agent with no manager answers "unsupported" (ADR-0081).
func TestBitLockerHandlersCheckTheirParameters(t *testing.T) {
	ea := &escrow.Agent{}
	handlers := map[string]func(context.Context, []byte) string{
		"change": changeBitLocker(ea, "suspend"),
		"enable": enableBitLocker(ea),
	}
	for hn, h := range handlers {
		for name, params := range map[string]string{
			"empty":         ``,
			"no volume":     `{"computer":"PC1"}`,
			"no computer":   `{"volume":"C:"}`,
			"unknown field": `{"computer":"PC1","volume":"C:","path":"x"}`,
			"not json":      `suspend`,
		} {
			out := h(context.Background(), []byte(params))
			if !strings.HasPrefix(out, agentproto.NativeResultPrefix) || !strings.Contains(out, `"bad_params"`) {
				t.Errorf("%s %s: %q", hn, name, out)
			}
		}
		out := h(context.Background(), []byte(`{"computer":"PC1","volume":"C:"}`))
		if !strings.Contains(out, `"unsupported"`) {
			t.Errorf("%s with no manager: %q", hn, out)
		}
	}
}

// The support log is private, is appended to, and starts over past a megabyte.
func TestOpenSupportLog(t *testing.T) {
	base := filepath.Join(t.TempDir(), "qa")
	write := func(s string) {
		t.Helper()
		f, err := openSupportLog(base)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = f.WriteString(s)
		_ = f.Close()
	}
	write("first\n")
	write("second\n")
	path := filepath.Join(base, "quick-assist.log")
	if b, _ := os.ReadFile(path); string(b) != "first\nsecond\n" {
		t.Fatalf("appended: %q", b)
	}
	// Unix modes mean nothing on Windows; there the base folder's DACL is checked (agent/quickassist, TestPrepareBaseKeepsOtherUsersOut).
	if st, _ := os.Stat(path); runtime.GOOS != "windows" && st.Mode().Perm() != 0o600 {
		t.Errorf("mode %v", st.Mode().Perm())
	}
	if err := os.WriteFile(path, make([]byte, supportLogMax+1), 0o600); err != nil {
		t.Fatal(err)
	}
	write("fresh\n")
	if b, _ := os.ReadFile(path); string(b) != "fresh\n" {
		t.Errorf("a log over the limit did not start over: %d bytes", len(b))
	}
	blocker := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(blocker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := openSupportLog(filepath.Join(blocker, "sub")); err == nil {
		t.Error("a base folder under a file was opened")
	}
}
