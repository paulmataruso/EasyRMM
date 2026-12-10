package inventory

import (
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// cleanPackageManagers keeps what an agent reported of winget and Chocolatey (ADR-0112): short text on one line, a time
// that is a time, and OK only for a program that is present. nil, from an agent that does not look, stays nil.
func cleanPackageManagers(in *agentproto.PackageManagers) *agentproto.PackageManagers {
	if in == nil {
		return nil
	}
	out := &agentproto.PackageManagers{Winget: cleanManager(in.Winget), Choco: cleanManager(in.Choco)}
	if t, err := time.Parse(time.RFC3339, in.CheckedAt); err == nil {
		out.CheckedAt = t.UTC().Format(time.RFC3339)
	}
	return out
}

func cleanManager(in agentproto.ManagerState) agentproto.ManagerState {
	out := agentproto.ManagerState{Present: in.Present, Version: text(in.Version, 64)}
	out.OK = in.OK && in.Present
	if !out.OK {
		out.Reason = text(strings.TrimSpace(in.Reason), agentproto.MaxManagerText)
	}
	return out
}
