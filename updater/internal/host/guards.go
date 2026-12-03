package host

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"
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

// The advisory locks the server takes before it changes a value the guards
// read: the job key ring's (server/internal/jobkeys, "JOBKEYRG") and the name
// move's (server/internal/namemoves, "namemv"). The rollback takes them in
// this order, the ring's first, as every changer does. The updater is a
// separate module, so the numbers are repeated here; the integration test
// holds each to the server's.
const (
	ringLock = int64(0x4a4f424b45595247)
	moveLock = int64(0x6e61_6d65_6d76)
)

// The wait for other servers to report that they are held (ADR-0052,
// "Rollback guards, as built").
const (
	instancesWait = 30 * time.Second
	instancesPoll = time.Second
)

// notHeldSQL counts the servers not held: recorded instances seen in the last
// two minutes (jobkeys.InstanceSeenWithin) that do not say they are held, and
// database connections named plain easyrmm-server (a server from before
// ADR-0057, which records nothing). Only for a database that has
// server_instances; in one without it every server's connections are plain and
// the count would refuse every rollback, so the answer is -1 (hasInstances).
const notHeldSQL = `((SELECT count(*) FROM public.server_instances WHERE NOT held AND seen_at > now() - interval '120 seconds')
	+ (SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND application_name = 'easyrmm-server'))`

// hasInstances says whether the database records server instances (the table
// is ADR-0057's).
func (d Docker) hasInstances(ctx context.Context, dir string) (bool, error) {
	out, err := d.Psql(ctx, dir, `/* has server_instances */ SELECT (to_regclass('public.server_instances') IS NOT NULL)::int;`, nil)
	return strings.HasSuffix(out, "1"), err
}

// serversNotHeld counts the servers not held, -1 when the database does not
// record them.
func (d Docker) serversNotHeld(ctx context.Context, dir string) (int, error) {
	has, err := d.hasInstances(ctx, dir)
	if err != nil || !has {
		return -1, err
	}
	out, err := d.Psql(ctx, dir, "/* the servers not held */\nSELECT "+notHeldSQL+"::text;", nil)
	if err != nil {
		return 0, err
	}
	return strconv.Atoi(lastLine(out))
}

func lastLine(s string) string {
	s = strings.TrimSpace(s)
	return s[strings.LastIndex(s, "\n")+1:]
}

// readGuards reads the three values from the PostgreSQL of the deployment in
// dir, which must be running. live is false for a backup's record (the newest
// key whose seed is held) and true before a rollback (the floor). A value that
// does not parse as an integer is unknown.
func (d Docker) readGuards(ctx context.Context, dir string, live bool) (Guards, error) {
	g, _, err := d.readGuardsIn(ctx, dir, live, false)
	return g, err
}

// readGuardsIn is readGuards; with locked it takes, in the one transaction
// psql runs, the ring's advisory lock and then the move's before it reads, so
// that a change admitted before the hold has committed by then and one after
// it finds the hold (the servers take the lock first and look at `hold` inside
// it). It also returns the servers not held, counted again inside the locks
// (-1 when the database does not record them).
func (d Docker) readGuardsIn(ctx context.Context, dir string, live, locked bool) (Guards, int, error) {
	has, err := d.Psql(ctx, dir, `SELECT (to_regclass('public.job_keys') IS NOT NULL)::int || ',' || (to_regclass('public.name_moves') IS NOT NULL)::int;`, nil)
	if err != nil {
		return Guards{}, 0, err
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
	sql, tail := "SET LOCAL lock_timeout = '"+guardTimeout+"';\n", ""
	want := 3
	if locked {
		sql += "SELECT pg_advisory_xact_lock(" + strconv.FormatInt(ringLock, 10) + ");\nSELECT pg_advisory_xact_lock(" + strconv.FormatInt(moveLock, 10) + ");\n"
		tail = " || '|-1'"
		want = 4
		has, err := d.hasInstances(ctx, dir)
		if err != nil {
			return Guards{}, 0, err
		}
		if has {
			tail = " || '|' || " + notHeldSQL + "::text"
		}
	}
	out, err := d.Psql(ctx, dir, sql+"SELECT ("+jobKey+")::text || '|' || ("+move+")::text || '|' || ("+authority+")::text"+tail+";", nil)
	if err != nil {
		return Guards{}, 0, err
	}
	parts := strings.Split(lastLine(out), "|")
	if len(parts) != want {
		return Guards{}, 0, fmt.Errorf("the rollback guards' values: unexpected %q", out)
	}
	notHeld := 0
	if locked {
		if notHeld, err = strconv.Atoi(strings.TrimSpace(parts[3])); err != nil {
			return Guards{}, 0, fmt.Errorf("the rollback guards' servers not held: unexpected %q", out)
		}
	}
	parse := func(s string) *int64 {
		v, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64)
		if err != nil {
			return nil
		}
		return &v
	}
	return Guards{JobKey: parse(parts[0]), Move: parse(parts[1]), Authority: parse(parts[2])}, notHeld, nil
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

// otherServers is the refusal for a server that is not held.
const otherServers = "another server shares this database and is not held, so it would keep changing it during the rollback (stop the ones on other hosts first; upgrade or stop an older one)"

// guardRefusals holds the server, waits for the others, then reads the live
// values under the advisory locks and compares them with the backup's record
// (ADR-0052, "Rollback guards"):
//
//  1. `hold` is written; a change to the ring or a name admitted before it has
//     committed by the read below, one after it is refused by the server.
//  2. Where the database records server instances, it waits up to 30 seconds
//     until every one seen in the last two minutes says it is held and no
//     connection named plain easyrmm-server is open.
//  3. In one transaction it takes the ring's lock and then the move's, reads
//     the values and counts the servers not held again.
//
// It returns the reasons, none when the rollback may go on. The caller removes
// the hold when it refuses.
func (u *Updater) guardRefusals(ctx context.Context, d *deployment, b *Backup) ([]string, error) {
	if err := statusDirOf(d.dataRoot).Hold(); err != nil {
		return nil, err
	}
	cannot := func(err error) []string {
		return []string{"the database cannot be asked what agents moved to, so the updater cannot tell whether restoring would strand agents: " + err.Error()}
	}
	wait, poll := u.guardWait, u.guardPoll
	if wait == 0 {
		wait = instancesWait
	}
	if poll == 0 {
		poll = instancesPoll
	}
	for waited := time.Duration(0); ; waited += poll {
		n, err := u.Docker.serversNotHeld(ctx, d.dir)
		if err != nil {
			return cannot(err), nil
		}
		if n <= 0 {
			break
		}
		if waited >= wait {
			return []string{otherServers}, nil
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(poll):
		}
	}
	live, notHeld, err := u.Docker.readGuardsIn(ctx, d.dir, true, true)
	if err != nil {
		return cannot(err), nil
	}
	var out []string
	if notHeld > 0 {
		out = append(out, otherServers)
	}
	var recorded Guards
	if b.Meta.Guards != nil {
		recorded = *b.Meta.Guards
	}
	return append(out, recorded.Refusals(live)...), nil
}
