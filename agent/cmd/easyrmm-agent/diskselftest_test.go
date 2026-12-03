package main

import (
	"context"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/agent/hardware"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The disk self-test handler takes exactly its parameters.
func TestDiskSelfTestHandlerChecksItsParameters(t *testing.T) {
	h := diskSelfTest(&hardware.Reader{})
	for name, params := range map[string]string{
		"empty":         ``,
		"no disk":       `{"action":"short"}`,
		"no action":     `{"disk":"PhysicalDrive0"}`,
		"unknown field": `{"action":"short","disk":"PhysicalDrive0","path":"C:"}`,
		"not json":      `short`,
	} {
		out := h(context.Background(), []byte(params))
		if !strings.HasPrefix(out, agentproto.NativeResultPrefix) || !strings.Contains(out, `"bad_params"`) {
			t.Errorf("%s: %q", name, out)
		}
	}
	// A bad action is refused by the reader before it touches a disk.
	out := h(context.Background(), []byte(`{"action":"abort","disk":"PhysicalDrive0"}`))
	if !strings.Contains(out, `"bad_params"`) {
		t.Errorf("%q", out)
	}
}
