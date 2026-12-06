// Package linuxrevert is keep-or-revert for Linux changes (ADR-0101): one POSIX
// sh library that arms a change on the computer before anything is changed,
// so that a systemd timer puts everything back when nobody keeps the change
// (see revert.sh for the whole contract).
//
// The firewall script and the SSH manager run the library through Script;
// hardening's linux.sh carries a pinned copy of BusyFunc.
package linuxrevert

import (
	_ "embed"
	"fmt"
	"strings"
)

//go:embed revert.sh
var library string

const (
	busyBegin  = "# RV_BUSY_BEGIN\n"
	busyEnd    = "# RV_BUSY_END\n"
	heredocEnd = "EASYRMM_RV_LIBRARY_EOF"
)

// Dir is where the host keeps its change records.
const Dir = "/var/lib/easyrmm-change"

// Library is the text of the sh library: the functions, with nothing run.
func Library() string { return library }

// Script is a complete sh script that writes the library to a temporary file,
// sources it (RV_LIB names the file, which rv_arm copies into the revert
// runner), and then runs body. The temporary file is removed when the script
// ends, by an EXIT trap that body must not replace.
func Script(body string) string {
	return "RV_LIB=$(mktemp) || exit 1\n" +
		"trap 'rm -f \"$RV_LIB\"' EXIT\n" +
		"cat >\"$RV_LIB\" <<'" + heredocEnd + "'\n" +
		library +
		heredocEnd + "\n" +
		". \"$RV_LIB\"\n" +
		body
}

// RestoreText is restore.sh for one change: the library, then one call with
// the operation ID, which is all that differs between changes. Its digest for
// a fixed ID is pinned in the tests.
func RestoreText(opID string) string {
	return library + fmt.Sprintf("\nrv_restore_main '%s' \"${1:-}\"\n", opID)
}

// BusyFunc is the text of rv_busy, the check every writing module makes
// before it changes anything. hardening/linux.sh holds the same text.
func BusyFunc() string {
	_, rest, ok := strings.Cut(library, busyBegin)
	if !ok {
		return ""
	}
	fn, _, _ := strings.Cut(rest, busyEnd)
	return fn
}

// Result is the last line a library function prints: "RV_RESULT code detail".
type Result struct {
	Code   string
	Detail string
}

// ParseResult reads the result line from a function's output.
func ParseResult(out string) (Result, bool) {
	lines := strings.Split(strings.TrimRight(out, "\n"), "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		rest, ok := strings.CutPrefix(lines[i], "RV_RESULT ")
		if !ok {
			continue
		}
		code, detail, _ := strings.Cut(rest, " ")
		return Result{Code: code, Detail: detail}, true
	}
	return Result{}, false
}

// Good reports whether the code is one a caller goes on with.
func (r Result) Good() bool {
	switch r.Code {
	case "armed", "kept", "reverted", "already_reverted", "already_kept", "status", "cleaned":
		return true
	}
	return false
}
