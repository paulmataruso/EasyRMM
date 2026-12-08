package relay

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// AuditNativeEnd is the row of a person ending a native device session (the close itself is audited by the end).
const AuditNativeEnd = "remote.rdp_native_end"

// Availability says whether a computer's own remote desktop can be opened in the Remote Desktop app, and if not, why: a refusal
// code of the contract and its sentence, for the console's dialog to show on the disabled choice.
type Availability struct {
	Available bool   `json:"available"`
	Code      string `json:"code,omitempty"`
	Text      string `json:"text,omitempty"`
}

// DeviceAvailability checks what a download for the computer would check, and mints nothing.
func (s *Service) DeviceAvailability(ctx context.Context, c access.Caller, device uuid.UUID) (Availability, error) {
	h, err := s.rdpDevice(ctx, c, device)
	if err != nil {
		return Availability{}, err
	}
	no := func(code string) (Availability, error) {
		return Availability{Code: code, Text: hvaccess.Refusals[code]}, nil
	}
	if !h.relayCapable {
		return no("agent_too_old")
	}
	platform, org, err := s.nativeSwitches(ctx, h.org)
	switch {
	case err != nil:
		return Availability{}, err
	case !platform:
		return no("gateway_off")
	case !org:
		return no("native_off")
	}
	if _, err := s.gatewayName(ctx); err != nil {
		if ae, ok := apperr.As(err); ok && ae.Code != "" {
			return no(ae.Code)
		}
		return Availability{}, err
	}
	return Availability{Available: true}, nil
}

// ListDevice answers a computer's native remote desktop sessions the caller may see: open ones first, then the latest ended
// ones. The caller needs the remote desktop right at the computer's site.
func (s *Service) ListDevice(ctx context.Context, c access.Caller, device uuid.UUID, limit int) ([]*Session, error) {
	h, err := s.rdpDevice(ctx, c, device)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermRemoteDesktop, rbac.Site(h.org, h.site)) {
		return nil, apperr.NotFound()
	}
	me := uuid.Nil
	if c.Principal != nil {
		me = c.Principal.UserID
	}
	out := []*Session{}
	longest := s.timings(ctx).max
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+sessionColumns+sessionFrom+` WHERE s.device_id = $1 AND s.kind = 'device_rdp'
			ORDER BY (s.state = 'closed'), s.created_at DESC LIMIT $2`, h.id, limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			x, err := scanSession(rows, me)
			if err != nil {
				return err
			}
			if x.State != hvaccess.RelayStateClosed {
				end := x.CreatedAt.Add(longest)
				x.EndsAt = &end
			}
			out = append(out, x)
		}
		return rows.Err()
	})
	return out, err
}

// EndDevice ends a native device session on request: the person who opened it, or anyone who may configure the computer. Ending
// is the safe direction, so it needs no step-up. Anyone else, and a session that is not this computer's, is not found.
func (s *Service) EndDevice(ctx context.Context, c access.Caller, session uuid.UUID) error {
	if c.Principal == nil {
		return apperr.Forbidden()
	}
	var x *Session
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		x, err = s.loadSession(ctx, tx, session, c.Principal.UserID)
		return err
	})
	if err != nil {
		return err
	}
	if x.Kind != hvaccess.KindDeviceRDP || x.State == hvaccess.RelayStateClosed {
		return apperr.NotFound()
	}
	h, err := s.rdpDevice(ctx, c, x.DeviceID)
	if err != nil {
		return err
	}
	at := rbac.Site(h.org, h.site)
	reason := hvaccess.CloseOperatorEnded
	if !x.Mine {
		if !c.Can(rbac.PermDeviceConfigure, at) {
			return apperr.NotFound()
		}
		reason = hvaccess.CloseManageEnded
	} else if !c.Can(rbac.PermRemoteDesktop, at) {
		return apperr.NotFound()
	}
	s.endByID(ctx, session, reason)
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return s.writeAudit(ctx, tx, c.Actor, AuditNativeEnd, audit.Success, x, h.name, map[string]any{"reason": reason})
	})
}
