package keystore

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The fleet encryption report, its history and the rotation a person asks for
// (ADR-0081, amended 2026-12-12). Nothing here holds or returns a key: the
// report is what agents reported and what the escrow rows say.

// Audit actions of a requested rotation (ADR-0007).
const ActionRotationRequested = "recovery_key.rotation_requested"

// Events of device_encryption_events.
const (
	EventAppeared          = "appeared"
	EventChanged           = "changed"
	EventRotated           = "rotated"
	EventRotationRequested = "rotation_requested"
	EventRemoved           = "removed"

	eventRetention          = 365 * 24 * time.Hour
	maxFleetRows            = 5000
	maxHistoryRows          = 500
	fleetEscrowed           = "escrowed"
	fleetNotEscrowed        = "not_escrowed"
	fleetNotApplicable      = "not_applicable"
	rotationRequestedDetail = "A person asked for the recovery key to be rotated."
)

// FleetFilter narrows the report to an organization, a site or a device
// group. Zero values mean no narrowing; the caller's scope applies always.
type FleetFilter struct {
	Org, Site, Group uuid.UUID
}

// FleetVolume is one encrypted volume of the fleet encryption report.
type FleetVolume struct {
	DeviceID       uuid.UUID `json:"deviceId"`
	DeviceName     string    `json:"deviceName"`
	OrganizationID uuid.UUID `json:"organizationId"`
	SiteID         uuid.UUID `json:"siteId"`
	VolumeID       string    `json:"volumeId"`
	Kind           string    `json:"kind"`
	Mount          string    `json:"mount"`
	// Status is BitLocker's conversion status in words, or LUKS's.
	Status string `json:"status"`
	// Method is the encryption method; Protection "on" or "off" (suspended).
	Method     string   `json:"method,omitempty"`
	Protection string   `json:"protection,omitempty"`
	Protectors []string `json:"protectors"`
	// Escrow is "escrowed" (a verified record), "not_escrowed", or "not_applicable"
	// (a volume that is not encrypted, or one the agent cannot or may not escrow;
	// EscrowReason says which).
	Escrow       string `json:"escrow"`
	EscrowReason string `json:"escrowReason,omitempty"`
	// LastRotation is when the latest recovery key was superseded by a new one.
	LastRotation *time.Time `json:"lastRotation,omitempty"`
	RotationDue  bool       `json:"rotationDue"`
	ReportedAt   time.Time  `json:"reportedAt"`
}

// FleetSummary counts the report's volumes.
type FleetSummary struct {
	Volumes      int `json:"volumes"`
	Encrypted    int `json:"encrypted"`
	Suspended    int `json:"suspended"`
	NotEscrowed  int `json:"notEscrowed"`
	RotationDue  int `json:"rotationDue"`
	NotEncrypted int `json:"notEncrypted"`
}

// FleetReport is the answer of EncryptionReport.
type FleetReport struct {
	Summary FleetSummary  `json:"summary"`
	Volumes []FleetVolume `json:"volumes"`
	// Truncated says there were more volumes than the report holds.
	Truncated bool `json:"truncated,omitempty"`
}

// HistoryEvent is one line of the history.
type HistoryEvent struct {
	ID         uuid.UUID `json:"id"`
	DeviceID   uuid.UUID `json:"deviceId"`
	DeviceName string    `json:"deviceName"`
	VolumeID   string    `json:"volumeId"`
	Kind       string    `json:"kind"`
	Mount      string    `json:"mount"`
	Event      string    `json:"event"`
	Detail     string    `json:"detail"`
	OccurredAt time.Time `json:"occurredAt"`
}

// canSeeFleet is the permission of the report: the devices' own.
func canSeeFleet(c access.Caller) error {
	if c.Principal == nil && !c.IsSystem() {
		return apperr.Forbidden()
	}
	return nil
}

// EncryptionReport lists the encrypted volumes of the devices the caller may
// see, narrowed by the filter. A device in an organization outside the dev
// scope is left out.
func (s *Service) EncryptionReport(ctx context.Context, c access.Caller, f FleetFilter) (*FleetReport, error) {
	if err := canSeeFleet(c); err != nil {
		return nil, err
	}
	out := &FleetReport{Volumes: []FleetVolume{}}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT v.device_id, d.hostname, v.organization_id, v.site_id, v.volume_id, v.kind, v.mount, v.status,
				v.method, v.protection, v.protectors, v.protector_kinds, v.escrow_state, v.reason, v.reported_at,
				coalesce((SELECT bool_or(e.state = 'verified') FROM recovery_key_escrows e WHERE e.device_id = v.device_id AND e.volume_id = v.volume_id), false),
				(SELECT max(e.updated_at) FROM recovery_key_escrows e WHERE e.device_id = v.device_id AND e.volume_id = v.volume_id AND e.state = 'superseded'),
				coalesce((SELECT bool_or(e.rotation_due) FROM recovery_key_escrows e WHERE e.device_id = v.device_id AND e.volume_id = v.volume_id AND e.state = 'verified'), false)
			FROM device_encrypted_volumes v JOIN devices d ON d.id = v.device_id
			WHERE ($1::uuid IS NULL OR v.organization_id = $1) AND ($2::uuid IS NULL OR v.site_id = $2) AND ($3::uuid IS NULL OR d.device_group_id = $3)
			ORDER BY d.hostname, v.mount, v.volume_id LIMIT $4`,
			nilUUID(f.Org), nilUUID(f.Site), nilUUID(f.Group), maxFleetRows+1)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var v FleetVolume
			var rawP, rawK []byte
			var verdict string
			var escrowed bool
			if err := rows.Scan(&v.DeviceID, &v.DeviceName, &v.OrganizationID, &v.SiteID, &v.VolumeID, &v.Kind, &v.Mount, &v.Status,
				&v.Method, &v.Protection, &rawP, &rawK, &verdict, &v.EscrowReason, &v.ReportedAt, &escrowed, &v.LastRotation, &v.RotationDue); err != nil {
				return err
			}
			var ps []protectorRef
			if err := json.Unmarshal(rawP, &ps); err != nil {
				return err
			}
			v.Protectors = make([]string, 0, len(ps))
			for _, p := range ps {
				v.Protectors = append(v.Protectors, p.ID)
			}
			var kinds []string
			if err := json.Unmarshal(rawK, &kinds); err != nil {
				return err
			}
			// What the agent reports of a BitLocker volume's protector types is
			// the word the report shows; a LUKS volume has its slots.
			if v.Kind == "bitlocker" && len(kinds) > 0 {
				v.Protectors = kinds
			}
			v.Escrow = fleetNotEscrowed
			switch {
			case escrowed:
				v.Escrow = fleetEscrowed
			case v.Kind == "bitlocker" && v.Status == "decrypted" && len(ps) == 0:
				v.Escrow, v.EscrowReason = fleetNotApplicable, "BitLocker is not on this volume."
			case verdict == agentproto.LUKSCannotEscrow || verdict == agentproto.LUKSManagedElsewhere:
				v.Escrow = fleetNotApplicable
			}
			if len(out.Volumes) >= maxFleetRows {
				out.Truncated = true
				break
			}
			out.Volumes = append(out.Volumes, v)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	// Dev-scope guard: an organization outside it has no escrow here.
	out.Volumes = slices.DeleteFunc(out.Volumes, func(v FleetVolume) bool { return !devscope.Allowed(v.OrganizationID) })
	for _, v := range out.Volumes {
		sm := &out.Summary
		sm.Volumes++
		if v.Status == "decrypted" {
			sm.NotEncrypted++
		} else {
			sm.Encrypted++
		}
		// Suspended is encrypted with protection off; a decrypted volume has none to suspend.
		if v.Protection == "off" && v.Status != "decrypted" {
			sm.Suspended++
		}
		if v.Escrow == fleetNotEscrowed {
			sm.NotEscrowed++
		}
		if v.RotationDue {
			sm.RotationDue++
		}
	}
	return out, nil
}

func nilUUID(u uuid.UUID) *uuid.UUID {
	if u == uuid.Nil {
		return nil
	}
	return &u
}

// EncryptionHistory lists the changes of the devices' volumes, newest first:
// of one device, or of the filter's scope.
func (s *Service) EncryptionHistory(ctx context.Context, c access.Caller, device uuid.UUID, f FleetFilter, limit int) ([]HistoryEvent, error) {
	if err := canSeeFleet(c); err != nil {
		return nil, err
	}
	if limit < 1 || limit > maxHistoryRows {
		limit = 100
	}
	out := []HistoryEvent{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT x.id, x.device_id, d.hostname, x.volume_id, x.kind, x.mount, x.event, x.detail, x.occurred_at, x.organization_id
			FROM device_encryption_events x JOIN devices d ON d.id = x.device_id
			WHERE ($1::uuid IS NULL OR x.device_id = $1) AND ($2::uuid IS NULL OR x.organization_id = $2)
				AND ($3::uuid IS NULL OR x.site_id = $3) AND ($4::uuid IS NULL OR d.device_group_id = $4)
			ORDER BY x.occurred_at DESC, x.id LIMIT $5`, nilUUID(device), nilUUID(f.Org), nilUUID(f.Site), nilUUID(f.Group), limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var e HistoryEvent
			var org uuid.UUID
			if err := rows.Scan(&e.ID, &e.DeviceID, &e.DeviceName, &e.VolumeID, &e.Kind, &e.Mount, &e.Event, &e.Detail, &e.OccurredAt, &org); err != nil {
				return err
			}
			if devscope.Allowed(org) {
				out = append(out, e)
			}
		}
		return rows.Err()
	})
	return out, err
}

// recordEvent writes one history line in the transaction that makes the change.
func recordEvent(ctx context.Context, tx pgx.Tx, d Device, volume, kind, mount, event, detail string) error {
	if len(detail) > 400 {
		detail = detail[:400]
	}
	_, err := tx.Exec(ctx, `INSERT INTO device_encryption_events (organization_id, site_id, device_id, volume_id, kind, mount, event, detail)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`, d.Org, d.Site, d.ID, volume, kind, mount, event, detail)
	return err
}

// volumeBefore is what the last report said of a volume.
type volumeBefore struct {
	Mount, Status, Method, Protection string
}

// changeDetail says in words what differs between two reports of a volume, or
// "" when nothing a person would care about does. A method or protection that
// was not reported before is not a change: older agents do not send them.
func changeDetail(old volumeBefore, v agentproto.EscrowVolume) string {
	var parts []string
	if old.Status != v.Status {
		parts = append(parts, fmt.Sprintf("state %s to %s", orNone(old.Status), orNone(v.Status)))
	}
	if old.Protection != "" && v.Protection != "" && old.Protection != v.Protection {
		parts = append(parts, fmt.Sprintf("protection %s to %s", old.Protection, v.Protection))
	}
	if old.Method != "" && v.Method != "" && old.Method != v.Method {
		parts = append(parts, fmt.Sprintf("method %s to %s", old.Method, v.Method))
	}
	return strings.Join(parts, "; ")
}

func orNone(s string) string {
	if s == "" {
		return "none"
	}
	return s
}

// Codes of a refused rotation request, in the audit's details.
const (
	rotateNoPermission = "no_permission"
	rotateStepUp       = "step_up_required"
	rotateNoKey        = "no_verified_key"
)

// RequestRotation asks for a volume's recovery key to be rotated: the agent
// adds a new one, escrows it, the server verifies it and only then the old one
// goes, as after a read (ADR-0081 section 5), without the ten-minute wait. It
// is for BitLocker and LUKS alike and needs the BitLocker permission and a
// step-up; it is audited whatever the outcome and it reveals no key. The agent
// takes it up at its next report, within the hour.
func (s *Service) RequestRotation(ctx context.Context, c access.Caller, deviceID uuid.UUID, volume string) error {
	if c.IsSystem() || c.Principal == nil {
		return apperr.Forbidden()
	}
	var d Device
	var kind string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `SELECT organization_id, site_id, hostname FROM devices WHERE id = $1`, deviceID).Scan(&d.Org, &d.Site, &d.Hostname); err != nil {
			return err
		}
		return tx.QueryRow(ctx, `SELECT kind FROM device_encrypted_volumes WHERE device_id = $1 AND volume_id = $2`, deviceID, volume).Scan(&kind)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return apperr.NotFound()
	}
	if err != nil {
		return err
	}
	d.ID = deviceID
	if !c.Can(rbac.PermDeviceView, rbac.Site(d.Org, d.Site)) {
		return apperr.NotFound()
	}
	refuse := func(code string, e error) error {
		werr := s.audit.Record(context.WithoutCancel(ctx), audit.Event{
			Actor: c.Actor, Action: ActionRotationRequested, Outcome: audit.Denied, OrganizationID: d.Org, SiteID: d.Site, DeviceID: deviceID,
			TargetType: "device", TargetID: deviceID.String(), Details: map[string]any{"code": code, "volumeId": volume},
		})
		s.warn("auditing a refused rotation request", werr)
		return e
	}
	if !c.Can(rbac.PermBitLockerManage, rbac.Site(d.Org, d.Site)) {
		return refuse(rotateNoPermission, apperr.Forbidden())
	}
	if !devscope.Allowed(d.Org) {
		return refuse("out_of_scope", apperr.Conflict("escrow_off", "Recovery-key escrow is off for this organization."))
	}
	if s.stepUp == nil {
		return refuse("no_step_up", apperr.Forbidden())
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return refuse(rotateStepUp, err)
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		// Due from the moment of the request, and past the ten minutes a read
		// waits: nobody is typing this key.
		tag, err := tx.Exec(ctx, `UPDATE recovery_key_escrows SET rotation_due = true, rotation_due_at = now() - make_interval(secs => $3), updated_at = now()
			WHERE device_id = $1 AND volume_id = $2 AND state = 'verified' AND NOT rotation_due`, deviceID, volume, RotateAfterRead.Seconds())
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			var open bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM recovery_key_escrows WHERE device_id = $1 AND volume_id = $2 AND state = 'verified' AND rotation_due)`,
				deviceID, volume).Scan(&open); err != nil {
				return err
			}
			if open {
				return apperr.Conflict("rotation_under_way", "A rotation of this volume's recovery key is already under way.")
			}
			return apperr.Conflict(rotateNoKey, "There is no verified recovery key for this volume to rotate. Add one first.")
		}
		if err := recordEvent(ctx, tx, d, volume, kind, "", EventRotationRequested, rotationRequestedDetail); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: ActionRotationRequested, Outcome: audit.Success, OrganizationID: d.Org, SiteID: d.Site, DeviceID: deviceID,
			TargetType: "device", TargetID: deviceID.String(), Details: map[string]any{"volumeId": volume, "kind": kind},
		})
	})
}

// PruneEncryptionEvents deletes history older than a year.
func (s *Service) PruneEncryptionEvents(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM device_encryption_events WHERE occurred_at < $1`, s.now().Add(-eventRetention))
		return err
	})
}
