package keystore

import (
	"context"
	"errors"
	"sort"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Checking every escrow again after a restore (ADR-0081, amended 2026-12-03).
//
// KEY MATERIAL: none of this code sees a key. A re-check is the check an
// upload gets (the keystore's VerifyEscrow: it opens the record with the
// organization's key inside the keystore and answers match or mismatch); the
// server stores the verdict. Asking the agent to escrow again only marks a
// record stale, which is what makes the next volume report ask for a new one
// the way it asks for any missing record.

// Audit actions of the re-check.
const (
	ActionRecheckStarted = "keystore.recheck_started"
	ActionRecheckFailed  = "keystore.recheck_failed"
	ActionReescrow       = "keystore.reescrow_requested"
)

// A record's re-check verdict (recovery_key_escrows.recheck).
const (
	RecheckDue        = "due"
	RecheckOK         = "ok"
	RecheckFailed     = "failed"
	RecheckUnreadable = "unreadable"
)

// What the console says of one escrowed protector after a restore.
const (
	// CheckFine: the record opens under the restored keystore.
	CheckFine = "fine"
	// CheckChecking: not settled yet.
	CheckChecking = "checking"
	// CheckAgain: it does not open; the protector must be escrowed again.
	CheckAgain = "again"
	// CheckWaiting: the agent was asked to escrow it again and has not yet.
	CheckWaiting = "waiting"
	// CheckLost: the organization's key cannot be opened (a KEK version is
	// missing), so escrowing again cannot help until it is restored.
	CheckLost = "lost"
	// CheckMissing: the computer reports a recovery key that nothing is kept
	// for, such as one made after the restored backup was taken. Its next
	// report asks the agent for it, on the ordinary escrow path.
	CheckMissing = "missing"
)

const recheckBatch = 25

// startRecheck marks every verified record to be checked again and opens a
// run. It returns how many records it marked.
func (s *Service) startRecheck(ctx context.Context, by, reason string) (int, error) {
	n := 0
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE recovery_key_escrows SET recheck = 'due', rechecked_at = NULL WHERE state = 'verified'`)
		if err != nil {
			return err
		}
		n = int(tag.RowsAffected())
		var finished *time.Time
		if n == 0 {
			now := s.now()
			finished = &now
		}
		if _, err := tx.Exec(ctx, `INSERT INTO keystore_recheck_runs (started_by, reason, records, finished_at) VALUES ($1, $2, $3, $4)`, by, reason, n, finished); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: audit.SystemActor("keystore"), Action: ActionRecheckStarted, Outcome: audit.Success, TargetType: "keystore",
			Details: map[string]any{"records": n, "reason": reason, "by": by},
		})
	})
	return n, err
}

// RecheckEscrow marks every escrowed key to be checked again against the
// keystore as it is now. It is for a keystore restored at the host, which the
// server did not see, and for a second look at any time; a restore from the
// console starts it by itself. Platform settings permission and a step-up.
func (s *Service) RecheckEscrow(ctx context.Context, c access.Caller) (int, error) {
	if err := s.guard(ctx, c, ActionRecheckStarted); err != nil {
		return 0, err
	}
	return s.startRecheck(ctx, c.Actor.Label, "requested")
}

// guard asks for the platform settings permission and a step-up, and audits a
// refusal, for the operations here that are not relayed to the keystore.
func (s *Service) guard(ctx context.Context, c access.Caller, action string) error {
	if c.Principal == nil || !c.CanGlobal(rbac.PermSettingsManage) {
		return apperr.Forbidden()
	}
	deny := func(code string) {
		s.warn("auditing "+action, s.audit.Record(context.WithoutCancel(ctx), audit.Event{
			Actor: c.Actor, Action: action, Outcome: audit.Denied, TargetType: "keystore", Details: map[string]any{"code": code},
		}))
	}
	if s.stepUp == nil {
		deny("no_step_up")
		return apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		deny("step_up_required")
		return err
	}
	return nil
}

// RecheckStep settles up to recheckBatch records that wait for a check. A
// keystore that cannot answer leaves them waiting. It returns how many it
// settled, and closes the run when none are left.
func (s *Service) RecheckStep(ctx context.Context) (int, error) {
	if s.ks == nil {
		return 0, nil
	}
	if err := s.ready(ctx); err != nil {
		return 0, nil //nolint:nilerr // a keystore that is not ready is not a failure: the records wait
	}
	type due struct {
		escrowRow
		key *EscrowKey
	}
	var todo []due
	// A record outside the dev scope is left waiting, and must not take a place
	// in the batch: it would be skipped on every step and, being among the
	// oldest, keep the others from ever being checked.
	var only *uuid.UUID
	if org, ok := devscope.Org(); ok {
		only = &org
	}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT e.id, e.device_id, e.organization_id, e.site_id, e.volume_id, e.protector_id, e.org_key_id, e.enc, e.ciphertext, e.fingerprint,
				k.version, k.public_key, k.wrapped_private, e.kind
			FROM recovery_key_escrows e
			JOIN keystore_org_keys k ON k.id = e.org_key_id
			WHERE e.recheck = 'due' AND e.state = 'verified' AND ($2::uuid IS NULL OR e.organization_id = $2)
			ORDER BY e.created_at LIMIT $1`, recheckBatch, only)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var p due
			p.key = &EscrowKey{}
			if err := rows.Scan(&p.id, &p.deviceID, &p.org, &p.site, &p.volume, &p.protector, &p.keyID, &p.enc, &p.ct, &p.fp,
				&p.key.Version, &p.key.Public, &p.key.Wrapped, &p.kind); err != nil {
				return err
			}
			p.key.ID = p.keyID
			todo = append(todo, p)
		}
		return rows.Err()
	})
	if err != nil {
		return 0, err
	}
	n := 0
	for _, p := range todo {
		// Every automatic behavior asks the dev-scope guard first.
		if !devscope.Allowed(p.org) {
			continue
		}
		verdict, err := s.recheckOne(ctx, p.key, &p.escrowRow)
		if err != nil {
			if errors.Is(err, ErrNotReady) || errors.Is(err, ErrUnavailable) {
				break
			}
			s.warn("checking an escrow record again", err)
			continue
		}
		if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			if _, err := tx.Exec(ctx, `UPDATE recovery_key_escrows SET recheck = $2, rechecked_at = now() WHERE id = $1 AND recheck = 'due'`, p.id, verdict); err != nil {
				return err
			}
			if verdict == RecheckOK {
				return nil
			}
			return s.audit.Write(ctx, tx, audit.Event{
				Actor: audit.SystemActor("keystore"), Action: ActionRecheckFailed, Outcome: audit.Failure,
				OrganizationID: p.org, SiteID: p.site, DeviceID: p.deviceID, TargetType: "device", TargetID: p.deviceID.String(),
				Details: map[string]any{"volumeId": p.volume, "protectorId": p.protector, "escrowId": p.id.String(), "kind": p.kind, "result": verdict},
			})
		}); err != nil {
			s.warn("recording an escrow re-check", err)
			continue
		}
		n++
	}
	if err := s.finishRuns(ctx); err != nil {
		return n, err
	}
	return n, nil
}

// finishRuns closes the open runs when no record waits for a check.
func (s *Service) finishRuns(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE keystore_recheck_runs SET finished_at = now() WHERE finished_at IS NULL
			AND NOT EXISTS (SELECT 1 FROM recovery_key_escrows WHERE recheck = 'due' AND state = 'verified')`)
		return err
	})
}

// recheckOne has the keystore open one record and returns the verdict to
// store. A keystore that cannot try is an error; a keystore that answers that
// it cannot open the organization's key is a verdict of its own.
func (s *Service) recheckOne(ctx context.Context, key *EscrowKey, r *escrowRow) (string, error) {
	cctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	res, err := s.ks.VerifyEscrow(cctx, r.id.String(), key.Wrapped, EscrowContext{
		Org: r.org.String(), Device: r.deviceID.String(), Volume: r.volume, Protector: r.protector, OrgKey: key.ID.String(), Kind: r.kind,
	}, r.enc, r.ct, r.fp)
	if err != nil {
		var re *RemoteError
		if errors.As(err, &re) {
			switch re.Code {
			case CodeVersionLost, CodeBadRequest:
				// The KEK version that wraps the organization's key is not in
				// this keystore, or the wrapped key is not one it can open.
				return RecheckUnreadable, nil
			}
			s.mu.Lock()
			s.statusAt = time.Time{}
			s.mu.Unlock()
			return "", errors.Join(ErrNotReady, err)
		}
		return "", err
	}
	if res == Match {
		return RecheckOK, nil
	}
	return RecheckFailed, nil
}

// CheckedProtector is one escrowed protector that is not fine after a restore.
type CheckedProtector struct {
	Volume    string `json:"volume"`
	Protector string `json:"protector"`
	Kind      string `json:"kind"`
	Result    string `json:"result"`
}

// CheckedDevice is a device's escrow after a restore: how many protectors are
// fine, and the ones that are not.
type CheckedDevice struct {
	DeviceID       uuid.UUID          `json:"deviceId"`
	Device         string             `json:"device"`
	OrganizationID uuid.UUID          `json:"organizationId"`
	Organization   string             `json:"organization"`
	Fine           int                `json:"fine"`
	Protectors     []CheckedProtector `json:"protectors"`
}

// RecheckRun says when the latest re-check began and whether it is done.
type RecheckRun struct {
	StartedAt  time.Time  `json:"startedAt"`
	StartedBy  string     `json:"startedBy"`
	Reason     string     `json:"reason"`
	FinishedAt *time.Time `json:"finishedAt,omitempty"`
}

// RecheckReport is what the console shows of the re-check: counts of
// protectors by standing, and the devices with their protectors that are not
// fine. It holds no key, ciphertext or fingerprint.
type RecheckReport struct {
	// Run is the latest run; nil when escrow was never checked again.
	Run      *RecheckRun     `json:"run,omitempty"`
	Fine     int             `json:"fine"`
	Checking int             `json:"checking"`
	Again    int             `json:"again"`
	Waiting  int             `json:"waiting"`
	Lost     int             `json:"lost"`
	Missing  int             `json:"missing"`
	Devices  []CheckedDevice `json:"devices"`
	// Truncated says more devices than are listed have escrow. Devices with a
	// protector that is not fine are listed first, so that the cut takes fine
	// ones before it takes any of those.
	Truncated bool `json:"truncated"`
}

const maxCheckedDevices = 500

// missingEscrow reports the recovery keys computers report that nothing is
// kept for: a BitLocker recovery password with no record, or a LUKS volume the
// agent can unlock, in an organization that escrows LUKS keys, with none. A
// restored database may be older than the key, and without this the volume
// would simply not be listed.
func missingEscrow(ctx context.Context, tx pgx.Tx, add func(CheckedDevice, CheckedProtector)) error {
	rows, err := tx.Query(ctx, `SELECT d.id, coalesce(d.hostname, ''), o.id, o.name, v.volume_id, v.protector, v.kind
		FROM (
			SELECT device_id, organization_id, volume_id, p ->> 'id' AS protector, kind
			FROM device_encrypted_volumes CROSS JOIN LATERAL jsonb_array_elements(protectors) AS p
			WHERE kind = 'bitlocker' AND NOT EXISTS (SELECT 1 FROM recovery_key_escrows e
				WHERE e.device_id = device_encrypted_volumes.device_id AND e.volume_id = device_encrypted_volumes.volume_id
					AND e.protector_id = p ->> 'id' AND e.state IN ('verified', 'pending', 'stale'))
			UNION ALL
			SELECT device_id, organization_id, volume_id, '', kind
			FROM device_encrypted_volumes l
			WHERE kind = 'luks' AND escrow_state = 'escrowable'
				AND EXISTS (SELECT 1 FROM keystore_org_settings s WHERE s.organization_id = l.organization_id AND s.luks_escrow)
				AND NOT EXISTS (SELECT 1 FROM recovery_key_escrows e
					WHERE e.device_id = l.device_id AND e.volume_id = l.volume_id AND e.state IN ('verified', 'pending', 'stale'))
		) v
		JOIN devices d ON d.id = v.device_id
		JOIN organizations o ON o.id = v.organization_id
		ORDER BY o.name, d.hostname, d.id, v.volume_id, v.protector`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var d CheckedDevice
		p := CheckedProtector{Result: CheckMissing}
		if err := rows.Scan(&d.DeviceID, &d.Device, &d.OrganizationID, &d.Organization, &p.Volume, &p.Protector, &p.Kind); err != nil {
			return err
		}
		add(d, p)
	}
	return rows.Err()
}

// standing is a protector's standing from its record's state and verdict: ""
// for a record the re-check says nothing of.
func standing(state string, recheck *string) string {
	v := ""
	if recheck != nil {
		v = *recheck
	}
	switch {
	case v == RecheckDue || state == "pending":
		return CheckChecking
	case v == RecheckUnreadable:
		return CheckLost
	case v == RecheckFailed && state == "stale":
		return CheckWaiting
	case v == RecheckFailed:
		return CheckAgain
	case state == "verified":
		return CheckFine
	}
	return ""
}

// RecheckResults reports where the re-check stands, for whoever manages
// platform settings. Before any run it reports none.
func (s *Service) RecheckResults(ctx context.Context, c access.Caller) (RecheckReport, error) {
	out := RecheckReport{Devices: []CheckedDevice{}}
	if !c.CanGlobal(rbac.PermSettingsManage) {
		return out, apperr.Forbidden()
	}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var run RecheckRun
		err := tx.QueryRow(ctx, `SELECT started_at, started_by, reason, finished_at FROM keystore_recheck_runs ORDER BY started_at DESC LIMIT 1`).
			Scan(&run.StartedAt, &run.StartedBy, &run.Reason, &run.FinishedAt)
		switch {
		case errors.Is(err, pgx.ErrNoRows):
			return nil
		case err != nil:
			return err
		}
		out.Run = &run
		index := map[uuid.UUID]int{}
		add := func(d CheckedDevice, p CheckedProtector) {
			switch p.Result {
			case CheckFine:
				out.Fine++
			case CheckChecking:
				out.Checking++
			case CheckAgain:
				out.Again++
			case CheckWaiting:
				out.Waiting++
			case CheckLost:
				out.Lost++
			case CheckMissing:
				out.Missing++
			}
			i, seen := index[d.DeviceID]
			if !seen {
				d.Protectors = []CheckedProtector{}
				out.Devices = append(out.Devices, d)
				i = len(out.Devices) - 1
				index[d.DeviceID] = i
			}
			if p.Result == CheckFine {
				out.Devices[i].Fine++
				return
			}
			out.Devices[i].Protectors = append(out.Devices[i].Protectors, p)
		}
		rows, err := tx.Query(ctx, `SELECT d.id, coalesce(d.hostname, ''), o.id, o.name, e.volume_id, e.protector_id, e.kind, e.state, e.recheck
			FROM recovery_key_escrows e
			JOIN devices d ON d.id = e.device_id
			JOIN organizations o ON o.id = e.organization_id
			WHERE e.state IN ('verified', 'pending', 'stale')
			ORDER BY o.name, d.hostname, d.id, e.volume_id, e.protector_id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var d CheckedDevice
			var p CheckedProtector
			var state string
			var recheck *string
			if err := rows.Scan(&d.DeviceID, &d.Device, &d.OrganizationID, &d.Organization, &p.Volume, &p.Protector, &p.Kind, &state, &recheck); err != nil {
				return err
			}
			if p.Result = standing(state, recheck); p.Result != "" {
				add(d, p)
			}
		}
		if err := rows.Err(); err != nil {
			return err
		}
		if err := missingEscrow(ctx, tx, add); err != nil {
			return err
		}
		// Problems first (the query order otherwise stands), then the cut.
		sort.SliceStable(out.Devices, func(i, j int) bool {
			return len(out.Devices[i].Protectors) > 0 && len(out.Devices[j].Protectors) == 0
		})
		if len(out.Devices) > maxCheckedDevices {
			out.Devices, out.Truncated = out.Devices[:maxCheckedDevices], true
		}
		return nil
	})
	return out, err
}

// EscrowAgain asks the agents whose escrowed key did not open under the
// restored keystore to send it again: one device, or every device when
// deviceID is nil. Each such record is marked stale, which is what makes the
// device's next volume report ask for a new one; the agent seals the
// protector it holds now to the organization's key and uploads it, and the
// keystore checks it like any upload. Records of an organization whose key
// cannot be opened are left alone, as escrowing again cannot help them. It
// returns how many records it marked.
func (s *Service) EscrowAgain(ctx context.Context, c access.Caller, deviceID *uuid.UUID) (int, error) {
	if err := s.guard(ctx, c, ActionReescrow); err != nil {
		return 0, err
	}
	n := 0
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `UPDATE recovery_key_escrows SET state = 'stale', updated_at = now()
			WHERE state = 'verified' AND recheck = 'failed' AND ($1::uuid IS NULL OR device_id = $1)
			RETURNING id, organization_id, site_id, device_id, volume_id, protector_id`, deviceID)
		if err != nil {
			return err
		}
		type marked struct {
			id, org, site, dev uuid.UUID
			vol, prot          string
		}
		var all []marked
		for rows.Next() {
			var m marked
			if err := rows.Scan(&m.id, &m.org, &m.site, &m.dev, &m.vol, &m.prot); err != nil {
				rows.Close()
				return err
			}
			all = append(all, m)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		n = len(all)
		for _, m := range all {
			if err := s.audit.Write(ctx, tx, audit.Event{
				Actor: c.Actor, Action: ActionReescrow, Outcome: audit.Success,
				OrganizationID: m.org, SiteID: m.site, DeviceID: m.dev, TargetType: "device", TargetID: m.dev.String(),
				Details: map[string]any{"volumeId": m.vol, "protectorId": m.prot, "escrowId": m.id.String()},
			}); err != nil {
				return err
			}
		}
		return nil
	})
	return n, err
}
