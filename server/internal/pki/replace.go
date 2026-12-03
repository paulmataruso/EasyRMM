package pki

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// Replacing the authority after a leak (ADR-0057, "Amended 2026-12-03"). The
// replacement has three settings rows beside the authority's own:
//
//	tls.internal_ca          the authority served now
//	tls.internal_ca.pending  a new authority made but not served yet (phase "both")
//	tls.internal_ca.retired  the old authority after the switch, kept until the
//	                         replacement is finished so that it can be rolled back
//
// Every function here is one step in a transaction the caller owns, so that a
// step and its audit record commit together, and each refuses a step that the
// state does not allow, which makes a retry harmless.

const (
	// generationSetting counts the switches to a new authority (ADR-0052's
	// rollback guards): the milliseconds of the switch, or one above the last
	// value when that is later, so that it never goes down, even across a
	// restore. The updater reads it with the backup and before a rollback.
	generationSetting = setting + ".generation"
	pendingSetting    = setting + ".pending"
	retiredSetting    = setting + ".retired"
	pendingAAD        = aad + ".pending"
	retiredAAD        = aad + ".retired"
)

// Phase is where a replacement stands.
type Phase string

// The phases.
const (
	// PhaseNone: no replacement.
	PhaseNone Phase = "none"
	// PhaseBoth: a new authority exists and agents are being taught it; the
	// old one is still served.
	PhaseBoth Phase = "both"
	// PhaseSwitched: the new authority is served; the old one is kept for a
	// rollback until the replacement is finished.
	PhaseSwitched Phase = "switched"
)

// Errors of a replacement, for the caller to name.
var (
	ErrReplacementPending = errors.New("pki: a replacement of the authority is already under way")
	ErrNoReplacement      = errors.New("pki: no replacement of the authority is under way")
	ErrNotSwitched        = errors.New("pki: the new authority is not served yet")
	ErrAlreadySwitched    = errors.New("pki: the new authority is already served")
)

// FingerprintHex is the SHA-256 of a certificate's DER in lowercase hex: the
// form agents report the certificates in their CA file in.
func FingerprintHex(der []byte) string {
	sum := sha256.Sum256(der)
	return hex.EncodeToString(sum[:])
}

// Addresses are the names and IP addresses the server certificate covers.
func (a *Authority) Addresses() ([]string, []net.IP) {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]string(nil), a.names...), append([]net.IP(nil), a.ips...)
}

// DER is the authority's certificate.
func (a *Authority) DER() []byte { return append([]byte(nil), a.ca.Raw...) }

// Info says which phase the replacement is in and the fingerprints (lowercase
// hex SHA-256) of the authorities it involves: the one served, the new one
// while it waits, and the old one after the switch.
type Info struct {
	Phase   Phase
	Served  string
	Pending string
	Retired string
	// BeganAt is when the replacement began.
	BeganAt time.Time
}

type replaceRow struct {
	Sealed string    `json:"sealed"`
	At     time.Time `json:"at"`
}

func readMaterial(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer, key, aadv string) (*material, *replaceRow, error) {
	var raw []byte
	err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, key).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil, nil
	}
	if err != nil {
		return nil, nil, err
	}
	var s replaceRow
	if err := json.Unmarshal(raw, &s); err != nil || s.Sealed == "" {
		return nil, nil, fmt.Errorf("pki: reading %s: malformed", key)
	}
	plain, err := sealer.Open(s.Sealed, []byte(aadv))
	if err != nil {
		return nil, nil, fmt.Errorf("pki: opening %s: %w", key, err)
	}
	var m material
	if err := json.Unmarshal(plain, &m); err != nil {
		return nil, nil, fmt.Errorf("pki: reading %s: %w", key, err)
	}
	return &m, &s, nil
}

func writeMaterial(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer, key, aadv string, m material, at time.Time) error {
	plain, err := json.Marshal(m)
	if err != nil {
		return err
	}
	sealed, err := sealer.Seal(plain, []byte(aadv))
	if err != nil {
		return err
	}
	value, err := json.Marshal(replaceRow{Sealed: sealed, At: at})
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `INSERT INTO settings (key, value) VALUES ($1, $2)
		ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now()`, key, value)
	return err
}

// servedMaterial reads the authority served now.
func servedMaterial(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer) (*material, error) {
	var raw []byte
	if err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, setting).Scan(&raw); err != nil {
		return nil, err
	}
	var s stored
	if err := json.Unmarshal(raw, &s); err != nil {
		return nil, err
	}
	plain, err := sealer.Open(s.Sealed, []byte(aad))
	if err != nil {
		return nil, err
	}
	var m material
	if err := json.Unmarshal(plain, &m); err != nil {
		return nil, err
	}
	return &m, nil
}

// Inspect reads the replacement's state.
func Inspect(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer) (Info, error) {
	cur, err := servedMaterial(ctx, tx, sealer)
	if err != nil {
		return Info{}, err
	}
	in := Info{Phase: PhaseNone, Served: FingerprintHex(cur.CACert)}
	if p, row, err := readMaterial(ctx, tx, sealer, pendingSetting, pendingAAD); err != nil {
		return Info{}, err
	} else if p != nil {
		in.Phase, in.Pending, in.BeganAt = PhaseBoth, FingerprintHex(p.CACert), row.At
	}
	if r, row, err := readMaterial(ctx, tx, sealer, retiredSetting, retiredAAD); err != nil {
		return Info{}, err
	} else if r != nil {
		in.Phase, in.Retired, in.BeganAt = PhaseSwitched, FingerprintHex(r.CACert), row.At
	}
	return in, nil
}

// Begin makes a new authority, with a new server key, and keeps it as the
// pending one. Nothing about what is served changes. It is refused while a
// replacement is under way.
func Begin(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer, now time.Time) (Info, error) {
	if err := lockReplacement(ctx, tx); err != nil {
		return Info{}, err
	}
	in, err := Inspect(ctx, tx, sealer)
	if err != nil {
		return Info{}, err
	}
	if in.Phase != PhaseNone {
		return in, ErrReplacementPending
	}
	fresh, err := generate(now)
	if err != nil {
		return Info{}, err
	}
	if err := writeMaterial(ctx, tx, sealer, pendingSetting, pendingAAD, fresh, now.UTC()); err != nil {
		return Info{}, err
	}
	in.Phase, in.Pending, in.BeganAt = PhaseBoth, FingerprintHex(fresh.CACert), now.UTC()
	return in, nil
}

// Pending loads the pending authority in memory, to issue the certificate the
// agents are asked to verify. It serves nothing.
func Pending(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer) (*Authority, error) {
	m, _, err := readMaterial(ctx, tx, sealer, pendingSetting, pendingAAD)
	if err != nil {
		return nil, err
	}
	if m == nil {
		return nil, ErrNoReplacement
	}
	return fromMaterial(*m, time.Now)
}

// Switch serves the new authority from the next start of the server: the
// pending authority becomes the served one and the old one is kept as the
// retired one. The stored server certificate goes, so that the next start
// issues one from the new authority.
func Switch(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer, now time.Time) (Info, error) {
	if err := lockReplacement(ctx, tx); err != nil {
		return Info{}, err
	}
	in, err := Inspect(ctx, tx, sealer)
	if err != nil {
		return Info{}, err
	}
	switch in.Phase {
	case PhaseNone:
		return in, ErrNoReplacement
	case PhaseSwitched:
		return in, ErrAlreadySwitched
	}
	p, _, err := readMaterial(ctx, tx, sealer, pendingSetting, pendingAAD)
	if err != nil {
		return Info{}, err
	}
	old, err := servedMaterial(ctx, tx, sealer)
	if err != nil {
		return Info{}, err
	}
	if err := writeMaterial(ctx, tx, sealer, retiredSetting, retiredAAD, *old, in.BeganAt); err != nil {
		return Info{}, err
	}
	value, err := seal(sealer, *p)
	if err != nil {
		return Info{}, err
	}
	if _, err := tx.Exec(ctx, `UPDATE settings SET value = $2, updated_at = $3 WHERE key = $1`, setting, value, now); err != nil {
		return Info{}, err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM settings WHERE key = $1`, pendingSetting); err != nil {
		return Info{}, err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM settings WHERE key = $1`, certSetting); err != nil {
		return Info{}, err
	}
	if err := bumpGeneration(ctx, tx, now); err != nil {
		return Info{}, err
	}
	return Info{Phase: PhaseSwitched, Served: FingerprintHex(p.CACert), Retired: in.Served, BeganAt: in.BeganAt}, nil
}

// Rollback undoes a replacement that is not finished. Before the switch it
// drops the pending authority; after it, it serves the retired authority
// again and drops the new one.
func Rollback(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer, now time.Time) (Info, error) {
	if err := lockReplacement(ctx, tx); err != nil {
		return Info{}, err
	}
	in, err := Inspect(ctx, tx, sealer)
	if err != nil {
		return Info{}, err
	}
	switch in.Phase {
	case PhaseNone:
		return in, ErrNoReplacement
	case PhaseBoth:
		if _, err := tx.Exec(ctx, `DELETE FROM settings WHERE key = $1`, pendingSetting); err != nil {
			return Info{}, err
		}
		return Info{Phase: PhaseNone, Served: in.Served}, nil
	}
	old, _, err := readMaterial(ctx, tx, sealer, retiredSetting, retiredAAD)
	if err != nil {
		return Info{}, err
	}
	value, err := seal(sealer, *old)
	if err != nil {
		return Info{}, err
	}
	if _, err := tx.Exec(ctx, `UPDATE settings SET value = $2, updated_at = $3 WHERE key = $1`, setting, value, now); err != nil {
		return Info{}, err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM settings WHERE key = $1`, retiredSetting); err != nil {
		return Info{}, err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM settings WHERE key = $1`, certSetting); err != nil {
		return Info{}, err
	}
	return Info{Phase: PhaseNone, Served: in.Retired}, nil
}

// Finish deletes the retired authority for good: its key leaked, so nothing
// keeps it once the new one works.
func Finish(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer) (Info, error) {
	if err := lockReplacement(ctx, tx); err != nil {
		return Info{}, err
	}
	in, err := Inspect(ctx, tx, sealer)
	if err != nil {
		return Info{}, err
	}
	switch in.Phase {
	case PhaseNone:
		return in, ErrNoReplacement
	case PhaseBoth:
		return in, ErrNotSwitched
	}
	if _, err := tx.Exec(ctx, `DELETE FROM settings WHERE key = $1`, retiredSetting); err != nil {
		return Info{}, err
	}
	return Info{Phase: PhaseNone, Served: in.Served, Retired: in.Retired}, nil
}

// lockReplacement serializes the steps that change a replacement, so that two
// servers (or a retry) never interleave them.
func lockReplacement(ctx context.Context, tx pgx.Tx) error {
	_, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext($1))`, pendingSetting)
	return err
}

// Generation is the generation of the last switch to a new authority, 0 when
// there was none.
func Generation(ctx context.Context, q interface {
	QueryRow(context.Context, string, ...any) pgx.Row
}) (int64, error) {
	var g int64
	err := q.QueryRow(ctx, `SELECT coalesce((SELECT (value #>> '{}')::bigint FROM settings WHERE key = $1), 0)`, generationSetting).Scan(&g)
	return g, err
}

// bumpGeneration records a switch: the larger of now in milliseconds and the
// last generation plus one.
func bumpGeneration(ctx context.Context, tx pgx.Tx, now time.Time) error {
	last, err := Generation(ctx, tx)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `INSERT INTO settings (key, value) VALUES ($1, to_jsonb($2::bigint))
		ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now()`, generationSetting, max(now.UnixMilli(), last+1))
	return err
}
