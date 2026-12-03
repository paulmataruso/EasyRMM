package audit

import (
	"log/slog"
	"slices"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// The restricted state (ADR-0062). A database whose identity row is missing
// cannot take a record: the append refuses, because the audit table may be
// one a restore is still loading. The server starts anyway, so that a super
// administrator can say in the console what happened (Settings, Audit log).
// Until then the logger refuses every record, except the four that signing
// in needs: those go to the server's log only, since a console nobody can
// sign in to could not be used to end the state.

// ReasonIdentityMissing is the reason the server gives for a missing
// identity row.
const ReasonIdentityMissing = "identity_missing"

// ErrRestricted is what a refused record returns. It reaches the console as
// 503 with the code audit_restricted.
var ErrRestricted error = apperr.Unavailable("audit_restricted",
	"The audit log is restricted: its identity row is missing, so no record can be written. A super administrator ends this under Settings, Audit log.")

// ErrNotRestricted is what ending the restricted state returns when the log
// is not restricted.
var ErrNotRestricted = apperr.Conflict("audit_not_restricted", "The audit log is not restricted. Nothing to end.")

// RestoreOutcome is what ending the restricted state did.
type RestoreOutcome struct {
	// ID is the new audit_log.restored record.
	ID                int64 `json:"id"`
	ForwardingStopped bool  `json:"forwardingStopped"`
}

// signInActions are the records the logger sends to the server's log only
// while it is restricted.
var signInActions = []string{"auth.login", "auth.mfa_verify", "auth.step_up", "auth.logout"}

// Restrict puts the logger in the restricted state. reason is a short code
// the console shows.
func (l *Logger) Restrict(reason string) { l.restricted.Store(&reason) }

// Lift ends the restricted state.
func (l *Logger) Lift() { l.restricted.Store(nil) }

// Restricted returns the reason appends are refused, or "".
func (l *Logger) Restricted() string {
	if r := l.restricted.Load(); r != nil {
		return *r
	}
	return ""
}

// whileRestricted handles a record in the restricted state: a sign-in record
// is logged and dropped, every other is refused.
func (l *Logger) whileRestricted(e Event) error {
	if !slices.Contains(signInActions, e.Action) {
		return ErrRestricted
	}
	slog.Warn("audit: not recorded, the audit log is restricted",
		"action", oneLine(e.Action), "outcome", oneLine(string(e.Outcome)), "actor", oneLine(e.Actor.Label), "ip", e.Actor.SourceIP.String())
	return nil
}

// oneLine keeps a value from the request on one log line.
func oneLine(s string) string {
	return strings.Map(func(r rune) rune {
		if r < ' ' || r == 0x7f {
			return ' '
		}
		return r
	}, s)
}
