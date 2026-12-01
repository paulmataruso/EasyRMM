package easypatch

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The EasyPatch agent's last check-in and repairs of it (ADR-0069, Part R).

// Timing.
const (
	// PollEvery is how often the engine is asked when its agents last
	// checked in.
	PollEvery = 5 * time.Minute
	// EngineSettle is how long the engine must have answered before
	// conditions about its agents are judged again: an outage of the
	// engine must not look like every agent going silent.
	EngineSettle = 15 * time.Minute
	// maxAgentPages bounds one organization's list in one pass.
	maxAgentPages = 100
)

// agentPoll is what the polls remember about the engine's reachability.
type agentPoll struct {
	mu sync.Mutex
	// okSince is when the polls began to succeed without a failure, zero
	// after one failed or before the first.
	okSince, lastOK time.Time
}

// SetClock sets the clock the service judges time by; tests set it.
func (s *Service) SetClock(now func() time.Time) { s.now = now }

// AgentsSettled reports whether conditions about the EasyPatch agents may
// be judged at now: the engine has answered every poll for EngineSettle, and
// the last one is recent. It is false while the engine is unreachable,
// for EngineSettle after it returns, and after the server starts.
func (s *Service) AgentsSettled(now time.Time) bool {
	s.poll.mu.Lock()
	defer s.poll.mu.Unlock()
	return !s.poll.okSince.IsZero() && now.Sub(s.poll.okSince) >= EngineSettle && now.Sub(s.poll.lastOK) < 2*PollEvery+time.Minute
}

func (s *Service) pollResult(ok bool, now time.Time) {
	s.poll.mu.Lock()
	defer s.poll.mu.Unlock()
	if !ok {
		s.poll.okSince = time.Time{}
		return
	}
	if s.poll.okSince.IsZero() {
		s.poll.okSince = now
	}
	s.poll.lastOK = now
}

// RunAgentPoll polls the engine every PollEvery until ctx ends.
func (s *Service) RunAgentPoll(ctx context.Context) {
	tick := time.NewTicker(PollEvery)
	defer tick.Stop()
	for {
		if err := s.PollAgents(ctx); err != nil && ctx.Err() == nil {
			s.log.Warn("easypatch: reading the agents' check-ins failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
	}
}

// PollAgents reads, with one list call per engine organization (more pages
// when it has more than the engine returns at once), when each linked
// endpoint's agent last checked in, and stores it as
// easypatch_devices.agent_seen_at. A failed call is a failed poll: nothing
// is judged until the engine has answered for EngineSettle.
func (s *Service) PollAgents(ctx context.Context) error {
	r, c, err := s.conn(ctx)
	if err != nil || r == nil {
		return err
	}
	var orgs []uuid.UUID
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT easypatch_id FROM easypatch_organizations ORDER BY easypatch_id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			orgs = append(orgs, id)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	var ids []uuid.UUID
	var seen []time.Time
	for _, org := range orgs {
		for page := 1; page <= maxAgentPages; page++ {
			p, err := c.Endpoints(ctx, org, page)
			if err != nil {
				s.noteError(err)
				s.pollResult(false, s.now())
				return fmt.Errorf("listing the endpoints of organization %s: %w", org, err)
			}
			for _, e := range p.Items {
				if e.LastCheckInAt != nil {
					ids, seen = append(ids, e.ID), append(seen, e.LastCheckInAt.UTC())
				}
			}
			if len(p.Items) == 0 || page*PageSize >= p.TotalCount {
				break
			}
		}
	}
	if len(ids) > 0 {
		err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, `UPDATE easypatch_devices e SET agent_seen_at = x.seen
				FROM unnest($1::uuid[], $2::timestamptz[]) AS x(endpoint, seen)
				WHERE e.endpoint_id = x.endpoint AND e.state = 'linked' AND e.agent_seen_at IS DISTINCT FROM x.seen`, ids, seen)
			return err
		})
		if err != nil {
			return err
		}
	}
	s.pollResult(true, s.now())
	return nil
}

// putsBack reads whether the build a device runs now has said what it
// accepts, and whether that lists agentproto.CapRepairPutBack, by the rule
// a job's capabilities are read with: a list kept from another build says
// nothing. An agent says it in its second heartbeat after it starts.
const putsBack = `SELECT agent_accepts IS NOT NULL AND agent_accepts_build IS NOT DISTINCT FROM coalesce(agent_sha256, agent_version),
		coalesce(agent_accepts @> ARRAY[$2::text], false) FROM devices WHERE id = $1`

// RepairOffer builds what repairing a device's EasyPatch agent in place
// needs: the packages of the version the device has, which the patching
// engine hosts, and the certificate authority to download them with. The
// engine hosts its own version's packages only, so a device left at an
// earlier one is offered the engine's, with the engine's address, where its
// EasyRMM agent can install it (agentproto.CapRepairPutBack). why says what
// stops it, "" when nothing does.
func (s *Service) RepairOffer(ctx context.Context, deviceID uuid.UUID) (_ *agentproto.RepairEasyPatch, why string, err error) {
	r, cl, err := s.operable(ctx)
	if err != nil {
		var ae *apperr.Error
		if errors.As(err, &ae) {
			return nil, ae.Message, nil
		}
		return nil, "", err
	}
	var t installTarget
	var said, capable bool
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) {
		if t, err = loadTarget(ctx, tx, deviceID); err != nil {
			return err
		}
		return tx.QueryRow(ctx, putsBack, deviceID, agentproto.CapRepairPutBack).Scan(&said, &capable)
	})
	if err != nil {
		return nil, "", err
	}
	capable = capable && said
	switch {
	case t.optedOut || t.removing:
		return nil, "The device is leaving patching.", nil
	case t.easyPatchOrg == nil:
		return nil, "The device's organization is not patched.", nil
	case formats(t.platform) == nil:
		return nil, "The EasyPatch agent is for Windows and Linux only.", nil
	case agentproto.EasyPatchArch(t.arch) == "":
		return nil, fmt.Sprintf("There is no EasyPatch agent for %s processors.", t.arch), nil
	}
	// The version the device reported; an agent whose program is gone
	// reports none, and the engine remembers the one it last saw.
	version := ""
	if t.report != nil {
		version = t.report.Version
	}
	if version == "" {
		var endpoint *uuid.UUID
		err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			err := tx.QueryRow(ctx, `SELECT endpoint_id FROM easypatch_devices WHERE device_id = $1 AND state = 'linked'`, deviceID).Scan(&endpoint)
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			return err
		})
		if err != nil {
			return nil, "", err
		}
		if endpoint != nil {
			d, err := cl.Endpoint(ctx, *endpoint)
			switch {
			case err == nil:
				version = d.Summary.AgentVersion
			case !capable:
				s.noteError(err)
				return nil, "The patching engine could not say which version of the EasyPatch agent this device has: " + message(epError(err)), nil
			default:
				// The agent itself never puts in an older version than it finds.
				s.noteError(err)
			}
		}
	}
	if version == "" && !capable {
		return nil, "EasyRMM does not know which version of the EasyPatch agent this device has, so it cannot offer the same one.", nil
	}
	server := strings.TrimRight(r.publicURL, "/")
	if server == "" {
		return nil, "The patching engine has no public address for agents to download from. Check that it runs with EASYRMM_PUBLIC_URL.", nil
	}
	list, err := cl.AgentPackages(ctx)
	if err != nil {
		s.noteError(err)
		return nil, "The patching engine could not list its agent packages: " + message(epError(err)), nil
	}
	arch := agentproto.EasyPatchArch(t.arch)
	// The packages of one version for the device: the one it has, or, for
	// an agent that installs it, the latest the engine hosts where that is
	// a later one or the device's is not known.
	of := func(wanted func(version string) bool) (out []agentproto.EasyPatchPackage) {
		for _, f := range formats(t.platform) {
			for _, p := range list {
				if !strings.EqualFold(p.Format, f) || !strings.EqualFold(p.Architecture, arch) || !wanted(p.Version) {
					continue
				}
				u := p.DownloadURL
				if !strings.HasPrefix(u, "https://") {
					u = server + "/" + strings.TrimLeft(u, "/")
				}
				out = append(out, agentproto.EasyPatchPackage{FileName: p.FileName, URL: u, Format: f, Arch: arch, Version: p.Version,
					Size: p.SizeBytes, SHA256: strings.ToLower(p.SHA256)})
				break
			}
		}
		return out
	}
	var out []agentproto.EasyPatchPackage
	if version != "" {
		out = of(func(v string) bool { return agentproto.SameVersion(v, version) })
	}
	if len(out) == 0 && capable {
		latest := ""
		for _, p := range list {
			if strings.EqualFold(p.Architecture, arch) && slices.ContainsFunc(formats(t.platform), func(f string) bool { return strings.EqualFold(p.Format, f) }) &&
				(latest == "" || agentproto.NewerVersion(p.Version, latest)) {
				latest = p.Version
			}
		}
		if latest != "" && (version == "" || agentproto.NewerVersion(latest, version)) {
			out = of(func(v string) bool { return agentproto.SameVersion(v, latest) })
		}
	}
	switch {
	case len(out) != 0:
	case version == "":
		return nil, fmt.Sprintf("The patching engine offers no EasyPatch agent for %s %s.", platformName(t.platform), arch), nil
	case !said:
		return nil, fmt.Sprintf("The patching engine no longer offers version %s of the EasyPatch agent for %s %s, and the EasyRMM agent on this device has not yet said whether it can put a later one in: it has just started or updated. Repair the EasyPatch agent again in a minute.",
			version, platformName(t.platform), arch), nil
	case !capable:
		return nil, fmt.Sprintf("The patching engine no longer offers version %s of the EasyPatch agent for %s %s, and the EasyRMM agent on this device is too old to put a later one in. It updates itself; repair the EasyPatch agent again after that.",
			version, platformName(t.platform), arch), nil
	default:
		return nil, fmt.Sprintf("The patching engine offers neither version %s of the EasyPatch agent for %s %s nor a later one, so it cannot be repaired.",
			version, platformName(t.platform), arch), nil
	}
	offer := &agentproto.RepairEasyPatch{CACert: caForAgent(r.caCert), Packages: out}
	if capable {
		offer.ServerURL = server
	}
	return offer, "", nil
}
