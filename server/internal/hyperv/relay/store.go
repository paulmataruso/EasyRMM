package relay

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func refusalErr(code, msg string) error { return apperr.Conflict(code, msg) }

// newSecret makes a 256-bit random value, as text for the one who must send it and as the hash that is stored.
func newSecret() (text string, hash []byte, err error) {
	b := make([]byte, 32)
	if _, err = rand.Read(b); err != nil {
		return "", nil, err
	}
	text = base64.RawURLEncoding.EncodeToString(b)
	return text, hashText(text), nil
}

func hashText(s string) []byte {
	h := sha256.Sum256([]byte(s))
	return h[:]
}

// normGUID returns a VM ID in the lower-case canonical form, accepting the braces Hyper-V tools print.
func normGUID(s string) (string, bool) {
	s = strings.TrimSpace(s)
	if strings.HasPrefix(s, "{") && strings.HasSuffix(s, "}") {
		s = s[1 : len(s)-1]
	}
	if len(s) != 36 {
		return "", false
	}
	u, err := uuid.Parse(s)
	if err != nil {
		return "", false
	}
	return u.String(), true
}

// hostRow is the Hyper-V host a session goes through.
type hostRow struct {
	id, org, site uuid.UUID
	name          string
	// relayCapable is whether the host's agent, as it last polled, lists native.hyperv_relay.v1 (hvaccess.CapabilityRelay).
	relayCapable bool
	// accountCapable is whether it also lists native.hyperv_console_account.v1: it can make a temporary console account.
	accountCapable bool
	// linux is set on a linked guest computer that is a Linux one (Remote Desktop is for Windows).
	linux bool
}

// host finds a Hyper-V host the caller may see: one in the caller's scope, with hyperv.view at its site, in the dev
// scope and a Windows computer. Anything else, another organization's host included, is not found.
func (s *Service) host(ctx context.Context, c access.Caller, id uuid.UUID) (*hostRow, error) {
	if c.Principal == nil && !c.IsSystem() {
		return nil, apperr.Forbidden()
	}
	var h hostRow
	var platform string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id, site_id, name, platform,
			coalesce(CASE WHEN agent_accepts_build IS NOT DISTINCT FROM coalesce(agent_sha256, agent_version) THEN agent_accepts END, '{}'::text[]) @> ARRAY[$2]::text[],
			coalesce(CASE WHEN agent_accepts_build IS NOT DISTINCT FROM coalesce(agent_sha256, agent_version) THEN agent_accepts END, '{}'::text[]) @> ARRAY[$3]::text[]
			FROM devices WHERE id = $1`, id, hvaccess.CapabilityRelay, hvaccess.CapabilityConsoleAccount).Scan(&h.id, &h.org, &h.site, &h.name, &platform, &h.relayCapable, &h.accountCapable)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if platform != "windows" || !devscope.Allowed(h.org) || !c.Can(rbac.PermHyperVView, rbac.Site(h.org, h.site)) {
		return nil, apperr.NotFound()
	}
	return &h, nil
}

// vm is what the host's latest inventory says of a VM.
type vm struct {
	id, name, state string
	taken           time.Time // when the host last read its inventory
}

// inventoryVM looks a VM up in the latest inventory the server holds for the host (the module's snapshot). A VM the
// inventory does not list, or a host with no inventory, is not found: only a VM the host has can be reached.
func (s *Service) inventoryVM(ctx context.Context, host uuid.UUID, vmID string) (*vm, error) {
	var raw []byte
	var taken time.Time
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT data, taken_at FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.inventory' AND params_hash = ''`, host).Scan(&raw, &taken)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	var inv struct {
		VMs []struct {
			ID    string `json:"id"`
			Name  string `json:"name"`
			State string `json:"state"`
		} `json:"vms"`
	}
	if err := json.Unmarshal(raw, &inv); err != nil {
		return nil, apperr.NotFound()
	}
	for _, v := range inv.VMs {
		if id, ok := normGUID(v.ID); ok && id == vmID {
			return &vm{id: id, name: cleanText(v.Name, 256), state: v.State, taken: taken}, nil
		}
	}
	return nil, apperr.NotFound()
}

// stateRefusal says whether a state from the inventory (snake case: running, running_critical, off) may be reached, and the
// refusal code if not.
func stateRefusal(state string) (string, bool) {
	p := pascal(state)
	if hvaccess.VMStateOK(p) {
		return "", true
	}
	if code, ok := hvaccess.VMStateRefusal(p); ok {
		return code, false
	}
	return "vm_not_running", false
}

func pascal(s string) string {
	var b strings.Builder
	up := true
	for _, r := range s {
		switch {
		case r == '_' || r == ' ' || r == '-':
			up = true
		case up:
			b.WriteString(strings.ToUpper(string(r)))
			up = false
		default:
			b.WriteRune(r)
		}
	}
	return b.String()
}

// cleanText keeps untrusted text short and free of control characters (plan section 8.5).
func cleanText(s string, n int) string {
	var b strings.Builder
	count := 0
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			continue
		}
		if count++; count > n {
			break
		}
		b.WriteRune(r)
	}
	return b.String()
}

// vmBusy says the VM has an open Hyper-V operation: a move, an export, a checkpoint apply, a disk merge, or an agent install in it
// (ADR-0104, plan section 9: a console would show the VM half way through it and a person could undo it by accident, and the
// install's guest steps must not be cut by a restart someone starts from the console).
func vmBusy(ctx context.Context, tx pgx.Tx, host uuid.UUID, vmID string) (bool, error) {
	var busy bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations WHERE (device_id = $1 OR $1 = ANY (peer_device_ids))
		AND lower(vm_id) = $2 AND settled_at IS NULL)
		OR EXISTS (SELECT 1 FROM hyperv_agent_installs WHERE host_device_id = $1 AND vm_id = $2
		AND state IN ('pending', 'preflight', 'starting', 'installing', 'enrolled', 'enrolled_waiting_approval'))`, host, vmID).Scan(&busy)
	return busy, err
}

const sessionColumns = `s.id, s.organization_id, s.site_id, s.device_id, coalesce(s.vm_id, ''), coalesce(s.vm_name, ''), s.kind, s.state, s.operator_id, coalesce(u.email, ''),
	s.credential_mode, s.guest_address, s.guest_port, s.created_at, s.opened_at, s.closed_at, s.close_reason, s.bytes_in, s.bytes_out, s.front, s.client_address, s.address_mismatch`

const sessionFrom = ` FROM hyperv_relay_sessions s LEFT JOIN users u ON u.id = s.operator_id`

func scanSession(row pgx.Row, me uuid.UUID) (*Session, error) {
	var x Session
	var port *int32
	err := row.Scan(&x.ID, &x.OrganizationID, &x.SiteID, &x.DeviceID, &x.VMID, &x.VMName, &x.Kind, &x.State, &x.OperatorID, &x.Operator,
		&x.CredentialMode, &x.GuestAddress, &port, &x.CreatedAt, &x.OpenedAt, &x.ClosedAt, &x.CloseReason, &x.BytesIn, &x.BytesOut, &x.Front, &x.ClientAddress, &x.AddressMismatch)
	if err != nil {
		return nil, err
	}
	if port != nil {
		p := int(*port)
		x.GuestPort = &p
	}
	x.Mine = x.OperatorID == me
	return &x, nil
}

// List answers a host's sessions the caller may see: open ones first, then the latest ended ones. The caller needs
// hyperv.view at the host's site.
func (s *Service) List(ctx context.Context, c access.Caller, hostID uuid.UUID, limit int) ([]*Session, error) {
	h, err := s.host(ctx, c, hostID)
	if err != nil {
		return nil, err
	}
	me := uuid.Nil
	if c.Principal != nil {
		me = c.Principal.UserID
	}
	out := []*Session{}
	longest := s.timings(ctx).max
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+sessionColumns+sessionFrom+` WHERE s.device_id = $1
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

// loadSession reads one session by ID, whoever it is for. Callers check who may see it.
func (s *Service) loadSession(ctx context.Context, tx pgx.Tx, id, me uuid.UUID) (*Session, error) {
	x, err := scanSession(tx.QueryRow(ctx, `SELECT `+sessionColumns+sessionFrom+` WHERE s.id = $1`, id), me)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return x, err
}

// writeAudit writes one audit record for a session, in tx. No secret is ever passed: the details are the fields the plan's
// section 8.4 lists.
func (s *Service) writeAudit(ctx context.Context, tx pgx.Tx, actor audit.Actor, action string, outcome audit.Outcome, x *Session, hostName string, extra map[string]any) error {
	details := map[string]any{
		"sessionId": x.ID.String(), "vmId": x.VMID, "vmName": x.VMName, "host": hostName, "kind": x.Kind,
		"credentialMode": x.CredentialMode, "purpose": x.Kind, "front": x.Front,
	}
	targetType, targetID := "hyperv_vm", x.VMID
	if x.Kind == hvaccess.KindDeviceRDP {
		// A device's own remote desktop names no VM: the computer is the target.
		delete(details, "vmId")
		delete(details, "vmName")
		targetType, targetID = "device", x.DeviceID.String()
	}
	if x.ClientAddress != nil {
		details["clientAddress"] = *x.ClientAddress
	}
	if x.GuestAddress != nil {
		details["guestAddress"] = *x.GuestAddress
	}
	if x.GuestPort != nil {
		details["guestPort"] = *x.GuestPort
	}
	for k, v := range extra {
		details[k] = v
	}
	return s.audit.Write(ctx, tx, audit.Event{
		Actor: actor, Action: action, OrganizationID: x.OrganizationID, SiteID: x.SiteID, DeviceID: x.DeviceID,
		TargetType: targetType, TargetID: targetID, Outcome: outcome, Details: details,
	})
}

func openAction(kind string) string {
	switch kind {
	case hvaccess.KindConsole:
		return hvaccess.AuditConsoleOpen
	case hvaccess.KindDeviceRDP:
		return hvaccess.AuditRemoteRDPNativeOpen
	}
	return hvaccess.AuditGuestRDPOpen
}

func closeAction(kind string) string {
	switch kind {
	case hvaccess.KindConsole:
		return hvaccess.AuditConsoleClose
	case hvaccess.KindDeviceRDP:
		return hvaccess.AuditRemoteRDPNativeClose
	}
	return hvaccess.AuditGuestRDPClose
}

func deniedAction(kind string) string {
	switch kind {
	case hvaccess.KindConsole:
		return hvaccess.AuditConsoleDenied
	case hvaccess.KindDeviceRDP:
		return hvaccess.AuditRemoteRDPNativeDenied
	}
	return hvaccess.AuditGuestRDPDenied
}

// denied records a refused open, for a person whose host is visible to them. The refusal code, never a secret, is the
// reason. A failed audit write does not change the answer.
func (s *Service) denied(ctx context.Context, c access.Caller, h *hostRow, kind, vmID, code string, extra map[string]any) {
	details := map[string]any{"vmId": vmID, "host": h.name, "kind": kind, "reason": code}
	for k, v := range extra {
		details[k] = v
	}
	targetType, targetID := "hyperv_vm", vmID
	if kind == hvaccess.KindDeviceRDP {
		delete(details, "vmId")
		targetType, targetID = "device", h.id.String()
	}
	err := s.audit.Record(ctx, audit.Event{
		Actor: c.Actor, Action: deniedAction(kind), OrganizationID: h.org, SiteID: h.site, DeviceID: h.id,
		TargetType: targetType, TargetID: targetID, Outcome: audit.Denied, Details: details,
	})
	if err != nil {
		s.log.Warn("hyperv relay: a denied open could not be audited", "error", err)
	}
}

// PurgeClosed deletes the rows of sessions closed more than 90 days ago.
func (s *Service) PurgeClosed(ctx context.Context) (int64, error) {
	var n int64
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `DELETE FROM hyperv_relay_sessions WHERE state = 'closed' AND closed_at < now() - make_interval(days => $1)`, hvaccess.LimitPurgeDays)
		n = tag.RowsAffected()
		return err
	})
	return n, err
}

// notRunningRefusal is the refusal for a VM the inventory lists as Off, Saved or changing state. The server holds the host's
// last inventory, not its live state, so the answer says plainly how old the state is and offers a refresh: a VM started
// from Hyper-V itself since then shows up after one. (The agent proves the state again on a real open.)
func notRunningRefusal(v *vm, now time.Time) error {
	age := "at the last refresh"
	if !v.taken.IsZero() {
		if d := now.Sub(v.taken); d < time.Minute {
			age = "less than a minute ago"
		} else if d < time.Hour {
			age = fmt.Sprintf("%d minutes ago", int(d/time.Minute))
		} else {
			age = fmt.Sprintf("%d hours ago", int(d/time.Hour))
		}
	}
	return refusalErr("vm_not_running", "The virtual machine was not running when the host's list was last read ("+age+"). Start it first. If you started it since, refresh the list and try again.")
}
