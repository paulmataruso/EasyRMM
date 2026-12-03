package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestAuditCommandArguments(t *testing.T) {
	for _, tc := range []struct {
		args []string
		want int
		msg  string
	}{
		{nil, 2, "usage:"},
		{[]string{"nope"}, 2, "usage:"},
		{[]string{"head", "extra"}, 2, `unexpected argument "extra"`},
		{[]string{"head", "--bogus"}, 2, ""},
		{[]string{"restored", "--discarded", "garbage"}, 2, "--discarded"},
		{[]string{"restored", "--discarded", "9007199254740992:none"}, 2, "2^53"},
		{[]string{"restored", "-h"}, 0, ""},
		// Valid arguments reach the configuration, which the test leaves empty.
		{[]string{"head"}, 1, "configuration error"},
		{[]string{"restored", "--discarded", "5:none", "--resumes-after", "3", "--force"}, 1, "configuration error"},
		{[]string{"stop-forwarding"}, 1, "configuration error"},
	} {
		t.Setenv("EASYRMM_PUBLIC_URL", "")
		t.Setenv("EASYRMM_SECRET_KEY", "")
		var out, errs bytes.Buffer
		if got := auditCommand(tc.args, &out, &errs); got != tc.want || !strings.Contains(errs.String(), tc.msg) {
			t.Errorf("audit %v = %d %q, want %d %q", tc.args, got, errs.String(), tc.want, tc.msg)
		}
	}
	if got := run([]string{"audit"}); got != 2 {
		t.Errorf("run audit = %d", got)
	}
}
