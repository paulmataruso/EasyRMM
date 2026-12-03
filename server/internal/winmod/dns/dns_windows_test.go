//go:build windows

package dns

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// TestScriptsOnWindows runs every DNS script in Windows PowerShell on stdin
// params. The runner has no DNS role, so each must say module_missing; a
// server with the role runs the reads only. Real role tests (a domain
// controller with every role) are a later manual step (ADR-0076, T1 and T2).
//
// audit_events counts events of the DNS audit log, which needs no module: on
// a computer without that log it answers with zero counts and says in its
// data that the log is not available.
func TestScriptsOnWindows(t *testing.T) {
	var others []winmod.Action
	var audit *winmod.Action
	for _, a := range Actions() {
		if a.Name == "dns.audit_events" {
			audit = &a
			continue
		}
		others = append(others, a)
	}
	rolekittest.RoleAbsentPath(t, "DnsServer", others)
	if audit == nil {
		t.Fatal("audit_events is not in the catalog")
	}
	t.Run("dns.audit_events", func(t *testing.T) {
		if res := rolekittest.Run(t, *audit, `{}`); !res.OK {
			t.Fatalf("audit_events: want an answer without the DNS audit log, got %+v", res)
		}
	})
}
