package keystore

import (
	"context"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// ActionDestroyVersion is the audit action of destroying an old KEK version.
const ActionDestroyVersion = "keystore.version_destroy"

// DestroyRetention is how long an old KEK version is kept after a newer one
// took over (ADR-0081 section 10, decided in review). The server cannot see
// the host's backup folder, so it keeps the version for as long as the
// longest period a backup that wraps keys with it is likely to be kept: the
// same 30 days as a superseded escrow record. A backup older than that is
// restored with the version's bundle by hand, or not at all.
const DestroyRetention = 30 * 24 * time.Hour

// KEKRetention says whether one old KEK version may be destroyed now and, when
// not, why not.
type KEKRetention struct {
	Version int `json:"version"`
	// Keys is how many organization keys still use the version.
	Keys int `json:"keys"`
	// SupersededAt is when a newer version took over; empty while the version
	// is the one in use or newer.
	SupersededAt *time.Time `json:"supersededAt,omitempty"`
	// DestroyableAfter is when the retention ends.
	DestroyableAfter *time.Time `json:"destroyableAfter,omitempty"`
	// Destroyable is true when no key uses the version and the retention has
	// passed.
	Destroyable bool `json:"destroyable"`
}

// retentionOf works out, for each version older than the primary, whether it
// may go. Versions the keystore no longer holds are left out.
func retentionOf(st Status, use []KEKUse, now time.Time) []KEKRetention {
	keys := map[int]int{}
	for _, u := range use {
		keys[u.Version] = u.Keys
	}
	out := []KEKRetention{}
	for _, v := range st.Versions {
		if v.State != "active" || v.Version >= st.Primary {
			continue
		}
		r := KEKRetention{Version: v.Version, Keys: keys[v.Version]}
		// A newer version took over when the oldest verified one above this
		// version was verified.
		var since *time.Time
		for _, n := range st.Versions {
			if n.Version > v.Version && n.RecoveryVerifiedAt != nil && (since == nil || n.RecoveryVerifiedAt.Before(*since)) {
				t := *n.RecoveryVerifiedAt
				since = &t
			}
		}
		if since != nil {
			after := since.Add(DestroyRetention)
			r.SupersededAt, r.DestroyableAfter = since, &after
			r.Destroyable = r.Keys == 0 && !now.Before(after)
		}
		out = append(out, r)
	}
	return out
}

// DestroyKEKVersion destroys an old KEK version: its sealed key and its
// recovery bundle. It is refused while an organization key is wrapped by the
// version, while the retention runs, and unless the recovery code opens the
// version's bundle. A step-up is asked, the audit records it, and nothing of
// the version is left to restore from this keystore.
func (s *Service) DestroyKEKVersion(ctx context.Context, c access.Caller, version int, code []byte) (int, error) {
	defer clear(code)
	if c.Principal == nil || !c.CanGlobal(rbac.PermSettingsManage) {
		return 0, apperr.Forbidden()
	}
	if version < 1 {
		return 0, apperr.Invalid("version", "Say which key version to destroy.")
	}
	if len(code) == 0 || len(code) > maxSecret {
		return 0, apperr.Invalid("code", "Enter the recovery code.")
	}
	// The step-up comes before what the keystore holds is looked at, so a
	// session without one learns nothing of it.
	if s.stepUp == nil {
		return 0, apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		s.warn("auditing "+ActionDestroyVersion, s.audit.Record(context.WithoutCancel(ctx), audit.Event{
			Actor: c.Actor, Action: ActionDestroyVersion, Outcome: audit.Denied, TargetType: "keystore",
			Details: map[string]any{"version": version, "code": "step_up_required"},
		}))
		return 0, err
	}
	st := s.RefreshStatus(ctx)
	use, err := s.KEKUsage(ctx)
	if err != nil {
		return 0, err
	}
	var found *KEKRetention
	for _, r := range retentionOf(st, use, s.now()) {
		if r.Version == version {
			found = &r
		}
	}
	switch {
	case found == nil:
		return 0, apperr.Conflict("keystore_version_not_old", "Only a key version older than the one in use can be destroyed.")
	case found.Keys > 0:
		return 0, apperr.Conflict("keystore_version_in_use", "Organization keys are still wrapped by this key version. They move to the new one by themselves; try again when none is left.")
	case !found.Destroyable:
		return 0, apperr.Conflict("keystore_version_retained", "This key version is kept for 30 days after a newer one took over, because a backup may still need it.")
	}
	r, err := s.console(ctx, c, ActionDestroyVersion, "code", Request{Op: OpWebDestroyVersion, Version: version, Code: code})
	if err != nil {
		return 0, err
	}
	return r.Version, nil
}
