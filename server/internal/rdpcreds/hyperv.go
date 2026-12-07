package rdpcreds

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// What a saved credential is opened for when a Hyper-V session asks (ADR-0079 as amended by ADR-0104).
const (
	// PurposeConsole opens a Hyper-V host's console of a VM: the credential is the host's, and it must be marked
	// allowed for VM consoles.
	PurposeConsole = "console"
	// PurposeGuestRDP opens RDP to a guest through the host: the credential is the linked guest device's.
	PurposeGuestRDP = "guest_rdp"
)

// Audit actions of the flag that lets a saved credential open a VM console.
const (
	ActionConsoleAllowed    = "rdp_credential.console_allowed"
	ActionConsoleDisallowed = "rdp_credential.console_disallowed"
)

// HypervUse is a Use made by a Hyper-V session. The Use is built from the session's own grant: Device, Organization and
// Site are those of the device whose credential it is (the host for a console, the linked guest for a guest RDP
// session). Purpose and VMID are written to the audit record of the use or of its refusal.
type HypervUse struct {
	Use
	Purpose string
	VMID    string
}

// extra adds the Hyper-V fields to an audit record's details; a nil receiver (the gateway's own use) adds nothing.
func (h *HypervUse) extra(m map[string]any) map[string]any {
	if h != nil {
		m["purpose"] = h.Purpose
		m["vmId"] = h.VMID
	}
	return m
}

// OpenForHyperv opens a saved credential for a Hyper-V session. Every check of OpenForSession applies as it is (the
// credential is the person's own or the device's shared one, on the device the grant is for; the person is active and
// holds remote desktop; the organization is in the dev scope; the session stepped up within the window), and a console
// needs the credential's flag too. The password is opened here and returned to the caller, which zeroes it; it is never
// returned to the browser or sent to the agent.
func (s *Service) OpenForHyperv(ctx context.Context, u HypervUse) (*Opened, error) {
	switch u.Purpose {
	case PurposeConsole, PurposeGuestRDP:
	default:
		return nil, errors.New("rdpcreds: a Hyper-V use needs a purpose")
	}
	return s.open(ctx, u.Use, &u)
}

// SetAllowedForVMConsole marks a saved credential of a host as allowed, or not, to open a VM console. Only the person who
// owns a personal credential, or a manager of the shared one, may change it. The caller has passed step-up.
func (s *Service) SetAllowedForVMConsole(ctx context.Context, c access.Caller, deviceID, id uuid.UUID, allowed bool) error {
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return err
	}
	var scope string
	var owner *uuid.UUID
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT scope, user_id FROM device_rdp_credentials WHERE id = $1 AND device_id = $2`, id, d.id).Scan(&scope, &owner)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return apperr.NotFound()
	}
	if err != nil {
		return err
	}
	site := rbac.Site(d.org, d.site)
	switch {
	case !devscope.Allowed(d.org):
		err = apperr.NotFound()
	case scope == ScopeUser && (owner == nil || c.Principal == nil || *owner != c.Principal.UserID):
		err = apperr.NotFound() // another person's credential is not there for this caller
	case scope == ScopeDevice:
		err = c.Require(rbac.PermRDPCredentialsManageShared, site)
	default:
		err = c.Require(rbac.PermRDPCredentialsSave, site)
	}
	if err == nil {
		err = c.Require(rbac.PermRemoteDesktop, site)
	}
	if err != nil {
		s.denied(ctx, c, d, "console_flag", err)
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var cr Credential
		err := tx.QueryRow(ctx, `UPDATE device_rdp_credentials SET allowed_for_vm_console = $3, updated_at = now() WHERE id = $1 AND device_id = $2
			RETURNING id, device_id, scope, label, domain, username, created_at, last_used_at`, id, d.id, allowed).
			Scan(&cr.ID, &cr.DeviceID, &cr.Scope, &cr.Label, &cr.Domain, &cr.Username, &cr.CreatedAt, &cr.LastUsedAt)
		if err != nil {
			return err
		}
		action := ActionConsoleDisallowed
		if allowed {
			action = ActionConsoleAllowed
		}
		return s.audit.Write(ctx, tx, s.event(c.Actor, d, action, audit.Success, &cr, nil))
	})
}
