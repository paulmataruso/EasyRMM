package host

import (
	"context"
	"fmt"
	"strconv"
	"strings"
)

// The rollback guards (ADR-0052, "Rollback guards"). A rollback after a
// confirmed upgrade restores a database from before everything done since.
// Three things done since leave agents unable to work with the restored
// server: a job key cut-over (moved agents trust no key the restored server
// holds), a move to a new name (they use an address it may not answer), and a
// switch to a new certificate authority (they trust only the new one). Each is
// counted by a value in the database; the backup records the value, and a
// rollback that would go back across a change is refused.

// Guards are the values the guards compare. A nil value is unknown: the query
// could not be answered, or the backup was taken by an updater without the
// guards.
type Guards struct {
	// JobKey: in a backup, the newest generation whose seed the database
	// holds; live, the floor, the generation of the newest key cut over to.
	JobKey *int64 `json:"jobKeyGeneration"`
	// Move is the newest name move's generation.
	Move *int64 `json:"moveGeneration"`
	// Authority is the generation of the last switch to a new certificate
	// authority.
	Authority *int64 `json:"authorityGeneration"`
}

// The baselines: the values of a database in which nothing of the kind has
// happened.
const (
	baselineJobKey    = 1
	baselineMove      = 0
	baselineAuthority = 0
)

// guardTimeout bounds each statement of the guards' query, so that a lock the
// server holds is a value that cannot be read, not a rollback that waits.
const guardTimeout = "10s"

// readGuards reads the three values from the PostgreSQL of the deployment in
// dir, which must be running. live is false for a backup's record (the newest
// key whose seed is held) and true before a rollback (the floor). A value that
// does not parse as an integer is unknown.
func (d Docker) readGuards(ctx context.Context, dir string, live bool) (Guards, error) {
	has, err := d.Psql(ctx, dir, `SELECT (to_regclass('public.job_keys') IS NOT NULL)::int || ',' || (to_regclass('public.name_moves') IS NOT NULL)::int;`, nil)
	if err != nil {
		return Guards{}, err
	}
	hasKeys, hasMoves := strings.HasPrefix(has, "1"), strings.HasSuffix(has, "1")
	jobKey := strconv.Itoa(baselineJobKey)
	if hasKeys {
		where := "sealed_seed IS NOT NULL"
		if live {
			where = "cut_over_at IS NOT NULL"
		}
		jobKey = "coalesce((SELECT max(generation) FROM public.job_keys WHERE " + where + "), " + jobKey + ")"
	}
	move := strconv.Itoa(baselineMove)
	if hasMoves {
		move = "coalesce((SELECT max(generation) FROM public.name_moves), 0)"
	}
	authority := "coalesce((SELECT (value #>> '{}')::bigint FROM public.settings WHERE key = 'tls.internal_ca.generation'), 0)"
	out, err := d.Psql(ctx, dir, "SET LOCAL lock_timeout = '"+guardTimeout+"';\nSELECT ("+jobKey+")::text || '|' || ("+move+")::text || '|' || ("+authority+")::text;", nil)
	if err != nil {
		return Guards{}, err
	}
	parts := strings.Split(out, "|")
	if len(parts) != 3 {
		return Guards{}, fmt.Errorf("the rollback guards' values: unexpected %q", out)
	}
	parse := func(s string) *int64 {
		v, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64)
		if err != nil {
			return nil
		}
		return &v
	}
	return Guards{JobKey: parse(parts[0]), Move: parse(parts[1]), Authority: parse(parts[2])}, nil
}

// Refusals lists why restoring a backup that recorded b would strand agents,
// given the live values: each live value above the backup's, a value the
// backup does not know with the live one above its baseline, and a live value
// that cannot be read. Empty when the rollback may go ahead. The server's
// console makes the same decision to hide Roll back
// (server/internal/httpapi/updaterapi).
func (b Guards) Refusals(live Guards) []string {
	var out []string
	check := func(strands, what string, backup, now *int64, base int64) {
		switch {
		case now == nil:
			out = append(out, "the database cannot say "+what+", so the updater cannot tell whether restoring would strand agents")
		case backup == nil && *now > base:
			out = append(out, "the backup does not record "+what+", and it has changed since the install began; "+strands)
		case backup != nil && *now > *backup:
			out = append(out, strands)
		}
	}
	check("agents moved to a signing key made after this backup; restoring it would leave them unable to accept anything from the server",
		"which signing key agents use", b.JobKey, live.JobKey, baselineJobKey)
	check("agents moved to a new address after this backup; restoring it would leave them unable to reach the server",
		"which address agents use", b.Move, live.Move, baselineMove)
	check("agents moved to a new certificate authority after this backup; restoring it would leave them unable to trust the server",
		"which certificate authority agents use", b.Authority, live.Authority, baselineAuthority)
	return out
}

// guardsRecord reads the values for a backup, from the running deployment's
// PostgreSQL. A failure is not fatal; the backup then records nothing, and a
// rollback treats every value as unknown (ADR-0052).
func (u *Updater) guardsRecord(ctx context.Context, dir string) *Guards {
	g, err := u.Docker.readGuards(ctx, dir, false)
	if err != nil {
		u.Log.Warn("the rollback guards' values were not recorded", "error", err)
		return nil
	}
	return &g
}

// guardRefusals reads the live values of the running deployment and compares
// them with the backup's record. The server is held first, so that a change
// to the ring or a name made before the hold has committed by now and one
// made after it is refused (ADR-0052). It returns the reasons, none when the
// rollback may go on. The caller removes the hold when it refuses.
func (u *Updater) guardRefusals(ctx context.Context, d *deployment, b *Backup) ([]string, error) {
	if err := statusDirOf(d.dataRoot).Hold(); err != nil {
		return nil, err
	}
	live, err := u.Docker.readGuards(ctx, d.dir, true)
	if err != nil {
		return []string{"the database cannot be asked what agents moved to, so the updater cannot tell whether restoring would strand agents: " + err.Error()}, nil //nolint:nilerr // an unreadable database is reported as a reason, not as a failure
	}
	var recorded Guards
	if b.Meta.Guards != nil {
		recorded = *b.Meta.Guards
	}
	return recorded.Refusals(live), nil
}
