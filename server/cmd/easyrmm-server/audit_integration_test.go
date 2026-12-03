//go:build integration

package main

import (
	"bytes"
	"regexp"
	"strings"
	"testing"
)

func TestAuditCommands(t *testing.T) {
	setEnv(t)
	if got := run([]string{"migrate"}); got != 0 {
		t.Fatalf("migrate = %d", got)
	}
	var out, errs bytes.Buffer
	runAudit := func(args ...string) int {
		out.Reset()
		errs.Reset()
		return auditCommand(args, &out, &errs)
	}

	if got := runAudit("head"); got != 0 || !regexp.MustCompile(`^\d+:([0-9a-f]{64}|none)\n$`).MatchString(out.String()) {
		t.Fatalf("head: %d %q %q", got, out.String(), errs.String())
	}
	head := strings.TrimSpace(out.String())
	if got := runAudit("restored", "--discarded", head); got != 0 || !strings.Contains(out.String(), "Recorded the restore as audit record") {
		t.Fatalf("restored: %d %q %q", got, out.String(), errs.String())
	}
	if got := runAudit("restored", "--resumes-after", "1"); got != 1 || !strings.Contains(errs.String(), "no such record") {
		t.Fatalf("restored --resumes-after a missing record: %d %q", got, errs.String())
	}
	if got := runAudit("stop-forwarding"); got != 0 || !strings.Contains(out.String(), "not set up") {
		t.Fatalf("stop-forwarding: %d %q %q", got, out.String(), errs.String())
	}
}
