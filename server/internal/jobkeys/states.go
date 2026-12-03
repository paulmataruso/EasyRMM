package jobkeys

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// DeviceState is where a device stands in the ring (ADR-0057, Console, "the
// devices' states"), read from the keys its agent last reported.
type DeviceState string

// The states. Each device has exactly one.
const (
	// StateCurrent trusts the key the server moves devices to, and nothing else.
	StateCurrent DeviceState = "current"
	// StateMoving trusts that key and older ones: its cut-over is owed.
	StateMoving DeviceState = "moving"
	// StateOlder does not trust that key yet. It follows when it next connects.
	StateOlder DeviceState = "older"
	// StateNeedsRepin trusts no key the server can sign with: it has to be
	// given the key on the computer itself.
	StateNeedsRepin DeviceState = "needs_repin"
	// StateUnknown trusts a key this server never held (besides one it holds).
	StateUnknown DeviceState = "unknown"
	// StateNotReporting has reported no keys: a build from before the report, or
	// one that never connected.
	StateNotReporting DeviceState = "not_reporting"
	// StateCannotFollow is a device that is not current and whose agent
	// update failed: it will not get a build that can follow by itself, and
	// has to be reinstalled (ADR-0057, Agents that cannot follow).
	StateCannotFollow DeviceState = "cannot_follow"
)

// DeviceStates lists the states in the order the console shows them.
var DeviceStates = []DeviceState{StateCurrent, StateMoving, StateOlder, StateNeedsRepin, StateUnknown, StateNotReporting, StateCannotFollow}

// OnlineWithin is how recently an agent must have been seen to count as
// online here (a heartbeat is about a minute).
const OnlineWithin = 5 * time.Minute

// target is the key devices are moved to: the newest during a rotation, the
// floor otherwise (the newest key is the floor once a rotation is finished).
func target(keys []Key, floor Key, rotating bool) Key {
	if rotating {
		return keys[len(keys)-1]
	}
	return floor
}

// classify decides a device's state from its report. keys is the ring,
// ascending.
func classify(keys []Key, tgt Key, report []reported) DeviceState {
	if len(report) == 0 {
		return StateNotReporting
	}
	var held, hasTarget, unknown bool
	for _, t := range report {
		i := slices.IndexFunc(keys, func(k Key) bool { return k.Public.Equal(ed25519.PublicKey(t.Key)) })
		if i < 0 {
			unknown = true
			continue
		}
		if keys[i].Held() {
			held = true
		}
		if keys[i].Public.Equal(tgt.Public) {
			hasTarget = true
		}
	}
	switch {
	case !held:
		return StateNeedsRepin
	case unknown:
		return StateUnknown
	case !hasTarget:
		return StateOlder
	case len(report) > 1:
		return StateMoving
	}
	return StateCurrent
}

// cannotFollow turns the state of a device whose agent update failed into
// StateCannotFollow, when the state is one an update would have moved it out
// of: no report, or a key set that lacks the target.
func cannotFollow(s DeviceState, updateFailed bool) DeviceState {
	if updateFailed && (s == StateNotReporting || s == StateOlder) {
		return StateCannotFollow
	}
	return s
}

// DeviceRow is one enrolled device with its state.
type DeviceRow struct {
	ID           uuid.UUID
	Name         string
	Organization string
	OrgID        uuid.UUID
	State        DeviceState
	Online       bool
	LastSeenAt   *time.Time
	ReportedAt   *time.Time
	// Generations are the generations of the keys it reports, ascending.
	Generations []int64
}

// StateCounts counts devices by state, and how many of each are offline.
type StateCounts struct {
	Total   map[DeviceState]int
	Offline map[DeviceState]int
}

// DeviceStates counts every enrolled device by its state and lists the
// devices of one state (all when state is empty), offline first within a
// state, at most limit of them after offset.
func (r *Ring) DeviceStates(ctx context.Context, state DeviceState, limit, offset int) (StateCounts, []DeviceRow, error) {
	counts := StateCounts{Total: map[DeviceState]int{}, Offline: map[DeviceState]int{}}
	for _, s := range DeviceStates {
		counts.Total[s], counts.Offline[s] = 0, 0
	}
	keys := r.Keys()
	if len(keys) == 0 {
		return counts, nil, nil
	}
	_, rotating := r.Progress()
	tgt := target(keys, r.Floor(), rotating)
	var all []DeviceRow
	now := r.now()
	err := r.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.id, d.name, o.name, d.organization_id, d.agent_last_seen_at, d.job_keys_report, d.job_keys_report_at,
				EXISTS (SELECT 1 FROM agent_updates u WHERE u.device_id = d.id AND u.state = 'failed')
			FROM devices d JOIN organizations o ON o.id = d.organization_id WHERE d.agent_public_key IS NOT NULL`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var (
				d   DeviceRow
				raw []byte
				rep []reported
				bad bool
			)
			if err := rows.Scan(&d.ID, &d.Name, &d.Organization, &d.OrgID, &d.LastSeenAt, &raw, &d.ReportedAt, &bad); err != nil {
				return err
			}
			if len(raw) > 0 {
				_ = json.Unmarshal(raw, &rep)
			}
			d.State = cannotFollow(classify(keys, tgt, rep), bad)
			d.Online = d.LastSeenAt != nil && now.Sub(*d.LastSeenAt) <= OnlineWithin
			for _, k := range rep {
				d.Generations = append(d.Generations, k.Generation)
			}
			slices.Sort(d.Generations)
			counts.Total[d.State]++
			if !d.Online {
				counts.Offline[d.State]++
			}
			if state == "" || d.State == state {
				all = append(all, d)
			}
		}
		return rows.Err()
	})
	if err != nil {
		return counts, nil, err
	}
	slices.SortFunc(all, func(a, b DeviceRow) int {
		switch {
		case a.Online != b.Online:
			if a.Online {
				return 1
			}
			return -1
		case a.Name != b.Name:
			if a.Name < b.Name {
				return -1
			}
			return 1
		}
		return slices.Compare(a.ID[:], b.ID[:])
	})
	if offset > len(all) {
		offset = len(all)
	}
	all = all[offset:]
	if limit > 0 && len(all) > limit {
		all = all[:limit]
	}
	return counts, all, nil
}

// RepinView is what an operator needs to give one device a key by hand.
type RepinView struct {
	State DeviceState
	// Needed is true for the two states a device cannot leave by itself.
	Needed bool
	// Generation and Key are the key to give it: the one the server signs with.
	Generation  int64
	Key         string
	Fingerprint string
	// Force is true when the device trusts a key the server never held, which
	// trust-key refuses to drop without --force.
	Force bool
	// Unknown are the fingerprints of the keys it trusts that this server never held.
	Unknown []string
	// Reasons say, in words, why the device is in its state.
	Reasons []string
}

// Repin describes how to re-pin a device (ADR-0057, Console, "A device's
// page"). It reads, and changes nothing.
func (r *Ring) Repin(ctx context.Context, device uuid.UUID) (RepinView, error) {
	keys := r.Keys()
	var v RepinView
	if len(keys) == 0 {
		return v, ErrNoSuchKey
	}
	_, rotating := r.Progress()
	tgt := target(keys, r.Floor(), rotating)
	// The key a device is given is one the server can sign with now: the floor
	// (what every device is moved to first), else the newest held key.
	give := r.Floor()
	if !give.Held() {
		for i := len(keys) - 1; i >= 0; i-- {
			if keys[i].Held() {
				give = keys[i]
				break
			}
		}
	}
	var raw []byte
	var bad bool
	err := r.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT job_keys_report, EXISTS (SELECT 1 FROM agent_updates WHERE device_id = $1 AND state = 'failed')
			FROM devices WHERE id = $1`, device).Scan(&raw, &bad)
	})
	if err != nil {
		return v, err
	}
	var rep []reported
	if len(raw) > 0 {
		_ = json.Unmarshal(raw, &rep)
	}
	v.State = cannotFollow(classify(keys, tgt, rep), bad)
	v.Generation, v.Key, v.Fingerprint = give.Generation, give.Encoded(), give.Fingerprint()
	for _, t := range rep {
		if _, ok := r.ByPublic(t.Key); !ok {
			v.Unknown = append(v.Unknown, agentproto.Fingerprint(t.Key))
		}
	}
	v.Force = len(v.Unknown) > 0
	v.Needed = v.State == StateNeedsRepin || v.State == StateUnknown
	switch v.State {
	case StateNeedsRepin:
		v.Reasons = []string{"The agent trusts no key this server can sign with, so it refuses every job and cannot be handed a new key by the server."}
	case StateUnknown:
		v.Reasons = []string{"The agent also trusts a key this server never held. It is moved with the next rotation, or now by hand."}
	case StateCannotFollow:
		v.Reasons = []string{"The agent's update failed, so it stays on the build it has, which cannot follow. Uninstall it and install it again with the install command."}
	case StateNotReporting:
		v.Reasons = []string{"The agent has not reported its keys: it is an older build, or it has not connected since the report was added."}
	}
	if len(v.Unknown) > 0 && v.State == StateNeedsRepin {
		v.Reasons = append(v.Reasons, "The key it trusts was lost with a restore or never made here.")
	}
	return v, nil
}
