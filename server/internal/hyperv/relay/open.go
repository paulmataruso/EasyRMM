package relay

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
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
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
)

// Display limits for a request.
const (
	minDim, maxDim = 320, 8192
	defaultWidth   = 1024
	defaultHeight  = 768
	minDPI, maxDPI = 72, 300
	defaultDPI     = 96
	maxUserLen     = 255
	maxPassLen     = 1024
	maxDomainLen   = 255
)

// The two kinds of console session (OpenResult.Mode). The enhanced one is Hyper-V's own: the guest signs in and the display
// has the size the session starts with. The basic one shows the VM's own display at the size its video has.
const (
	ModeBasic    = "basic"
	ModeEnhanced = "enhanced"
)

// opened is a validated request.
type opened struct {
	in   OpenInput
	addr netip.Addr
	port int
	vmID string
}

// validate checks the shape of a request. It returns the first refusal; nothing has been read from the database yet.
func validate(in OpenInput) (*opened, error) {
	if in.Kind == hvaccess.KindDeviceRDP {
		// A computer's own remote desktop is not opened through the browser relay and guacd.
		return nil, apperr.Invalid("kind", "Choose a console or a remote desktop session.")
	}
	return validateRequest(in, true)
}

// validateRequest checks a request. A native session takes no credential (the person types it in the Remote Desktop app), so
// its check skips that part; device RDP also names no VM.
func validateRequest(in OpenInput, credential bool) (*opened, error) {
	f := apperr.Fields{}
	vmID, ok := normGUID(in.VMID)
	if in.Kind == hvaccess.KindDeviceRDP {
		ok, vmID = in.VMID == "", ""
	}
	f.Check(ok, "vmId", "Send the virtual machine's ID.")
	o := &opened{in: in, vmID: vmID}
	switch in.Kind {
	case hvaccess.KindDeviceRDP:
		f.Check(in.Address == "" && in.Port == 0, "address", "A remote desktop session to a computer has no address or port.")
	case hvaccess.KindConsole:
		f.Check(in.Address == "" && in.Port == 0, "address", "A console has no address or port.")
	case hvaccess.KindGuestRDP:
		addr, err := ParseGuestAddress(in.Address)
		f.Check(err == nil, "address", "Choose one of the addresses the host can see for this virtual machine.")
		o.addr = addr
		o.port = in.Port
		if o.port == 0 {
			o.port = hvaccess.GuestRDPDefaultPort
		}
		f.Check(o.port >= 1 && o.port <= 65535 && o.port != hvaccess.ConsolePort, "port", "Use a port from 1 to 65535 other than 2179.")
		if o.port != hvaccess.GuestRDPDefaultPort && o.port >= 1 && o.port <= 65535 {
			f.Check(in.Confirm == fmt.Sprintf("port:%d", o.port), "confirm", fmt.Sprintf("Confirm the port by sending exactly: port:%d", o.port))
		}
	default:
		f.Check(false, "kind", "Choose a console or a remote desktop session.")
	}
	c := in.Credential
	if !credential {
		f.Check(c.SavedID == nil && c.Username == "" && c.Domain == "" && len(c.Password) == 0 && !c.Temporary && !c.Auto, "credential", "The Remote Desktop app asks for the account itself.")
	} else if c.Auto {
		f.Check(!c.Temporary && c.SavedID == nil && c.Username == "" && c.Domain == "" && len(c.Password) == 0, "credential", "Ask for the account to be chosen, or send an account, not both.")
		f.Check(in.Kind == hvaccess.KindConsole || in.Kind == hvaccess.KindGuestRDP, "credential", "An account is chosen for a console or a remote desktop session.")
	} else if c.Temporary {
		f.Check(in.Kind == hvaccess.KindConsole, "credential", "A temporary account is for a console only.")
		f.Check(c.SavedID == nil && c.Username == "" && c.Domain == "" && len(c.Password) == 0, "credential", "Ask for a temporary account, or send an account, not both.")
	} else if c.SavedID == nil {
		f.Check(c.Username != "" && len(c.Username) <= maxUserLen && validText(c.Username), "credential.username", "Enter the account name.")
		f.Check(len(c.Password) > 0 && len(c.Password) <= maxPassLen && validPassword(c.Password), "credential.password", "Enter the password (at most 1024 characters).")
		f.Check(len(c.Domain) <= maxDomainLen && validText(c.Domain), "credential.domain", "Use at most 255 characters.")
	} else {
		f.Check(len(c.Password) == 0 && c.Username == "" && c.Domain == "", "credential", "Send a saved credential or an account, not both.")
	}
	f.Check((in.Size.Width == 0 || (in.Size.Width >= minDim && in.Size.Width <= maxDim)) && (in.Size.Height == 0 || (in.Size.Height >= minDim && in.Size.Height <= maxDim)), "size", "Use a width and height from 320 to 8192.")
	f.Check(in.DPI == 0 || (in.DPI >= minDPI && in.DPI <= maxDPI), "dpi", "Use a resolution from 72 to 300.")
	if err := f.Err(); err != nil {
		return nil, err
	}
	return o, nil
}

func validText(s string) bool {
	for _, r := range s {
		if r < 0x20 || r == 0x7f || r == 0xFFFD {
			return false
		}
	}
	return true
}

func validPassword(p []byte) bool {
	for _, b := range p {
		if b == 0 {
			return false
		}
	}
	return true
}

// ParseGuestAddress reads the guest address of a guest RDP request: one literal IP address, never a name, and none of the
// addresses a relay must never be pointed at. The host's agent checks again, from Hyper-V's own configuration and the
// host's own view of the network; this is the first line, so an obvious mistake or attack is refused before any job exists.
func ParseGuestAddress(s string) (netip.Addr, error) {
	a, err := netip.ParseAddr(strings.TrimSpace(s))
	if err != nil {
		return netip.Addr{}, errors.New("not an address")
	}
	if a.Zone() != "" {
		return netip.Addr{}, errors.New("an address with a zone")
	}
	a = a.Unmap()
	switch {
	// Cloud metadata services: never a VM's remote desktop (other link-local addresses stay, since a VM may use one).
	case a == netip.AddrFrom4([4]byte{169, 254, 169, 254}), a == netip.MustParseAddr("fd00:ec2::254"):
		return netip.Addr{}, errors.New("an address a relay never connects to")
	case a.IsLoopback(), a.IsUnspecified(), a.IsMulticast(), a == netip.AddrFrom4([4]byte{255, 255, 255, 255}),
		netip.MustParsePrefix("0.0.0.0/8").Contains(a), netip.MustParsePrefix("64:ff9b::/96").Contains(a),
		netip.MustParsePrefix("2002::/16").Contains(a), netip.MustParsePrefix("::ffff:0:0/96").Contains(a):
		return netip.Addr{}, errors.New("an address a relay never connects to")
	}
	return a, nil
}

// Open starts a session: it checks who may, writes the row, makes the ticket and the agent's token, asks the host's agent
// to open its end, and answers the one-time ticket for the browser. The caller has passed step-up; the credential's
// password is a Secret the service zeroes.
func (s *Service) Open(ctx context.Context, c access.Caller, in OpenInput) (*OpenResult, error) {
	pw := in.Credential.Password
	transferred := false
	defer func() {
		if !transferred {
			pw.Zero()
		}
	}()
	if !s.Available() {
		return nil, apperr.Unavailable("guacd_unavailable", "Consoles are not available on this server: its remote desktop service (guacd) is not set up.")
	}
	if c.Principal == nil || c.IsSystem() {
		return nil, apperr.Forbidden()
	}
	o, err := validate(in)
	if err != nil {
		return nil, err
	}
	if in.Credential.SavedID != nil && s.creds == nil {
		return nil, apperr.Invalid("credential", "Saved credentials are not available on this server. Type the account.")
	}
	if in.Credential.SavedID != nil && s.creds == nil {
		return nil, apperr.Invalid("credential", "Saved credentials are not available on this server. Type the account.")
	}
	h, err := s.host(ctx, c, in.Host)
	if err != nil {
		return nil, err
	}
	deny := func(code string, err error) (*OpenResult, error) {
		s.denied(ctx, c, h, in.Kind, o.vmID, code, nil)
		return nil, err
	}
	if !h.relayCapable {
		// An agent that does not list the relay capability would leave the job queued until it expired.
		return deny("agent_too_old", Refusal("agent_too_old"))
	}
	v, guestRow, linked, code, err := s.authorize(ctx, c, h, in.Kind, o.vmID)
	if err != nil {
		if code != "" {
			return deny(code, err)
		}
		return nil, err
	}
	if in.Kind == hvaccess.KindGuestRDP {
		if guestRow != nil && guestRow.linux {
			return deny("guest_not_windows", Refusal("guest_not_windows"))
		}
		if err := s.checkGuestTarget(ctx, h.id, o.vmID, o.addr); err != nil {
			if ae, ok := apperr.As(err); ok && ae.Code != "" {
				return deny(ae.Code, err)
			}
			return nil, err
		}
	}
	if in.Credential.Auto {
		if in, err = s.autoCredential(ctx, c, in, h, linked, guestRow); err != nil {
			return nil, err
		}
	}
	if in.Credential.Temporary && !h.accountCapable {
		// An agent without the account capability would refuse the parameter; the dialog offers the typed account instead.
		return deny("agent_too_old", Refusal("agent_too_old"))
	}
	cred, err := s.checkCredential(in, h, linked, guestRow)
	if err != nil {
		return deny("credential", err)
	}
	clip := false
	if in.Kind == hvaccess.KindGuestRDP {
		if clip, err = s.GuestClipboard(ctx, h.org); err != nil {
			return nil, err
		}
	}
	ticket, ticketHash, err := newSecret()
	if err != nil {
		return nil, err
	}
	token, tokenHash, err := newSecret()
	if err != nil {
		return nil, err
	}
	id := uuid.New()
	now := s.now()
	row := &Session{ID: id, OrganizationID: h.org, SiteID: h.site, DeviceID: h.id, VMID: o.vmID, VMName: v.name, Kind: in.Kind, State: hvaccess.RelayStatePending,
		OperatorID: c.Principal.UserID, Operator: c.Actor.Label, CredentialMode: hvaccess.CredentialModeTyped, CreatedAt: now, Mine: true}
	if in.Credential.SavedID != nil {
		row.CredentialMode = hvaccess.CredentialModeSaved
	}
	if in.Credential.Temporary {
		row.CredentialMode = hvaccess.CredentialModeTemporary
	}
	if in.Kind == hvaccess.KindGuestRDP {
		a, p := o.addr.String(), o.port
		row.GuestAddress, row.GuestPort = &a, &p
	}
	var replaced []uuid.UUID
	var takes []string
	var grant *uuid.UUID
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "hvrelay:"+h.id.String()); err != nil {
			return err
		}
		busy, err := vmBusy(ctx, tx, h.id, o.vmID)
		if err != nil {
			return err
		}
		if busy {
			return Refusal("vm_busy")
		}
		// A second open from the same web session replaces its first; another person's console is taken over by this one
		// (a second console on a VM takes over the first), and the answer says so.
		rows, err := tx.Query(ctx, `SELECT id, web_session_id, operator_id, coalesce((SELECT email FROM users WHERE id = operator_id), '') FROM hyperv_relay_sessions
			WHERE device_id = $1 AND vm_id = $2 AND kind = $3 AND state <> 'closed'`, h.id, o.vmID, in.Kind)
		if err != nil {
			return err
		}
		for rows.Next() {
			var sid, web, op uuid.UUID
			var label string
			if err := rows.Scan(&sid, &web, &op, &label); err != nil {
				rows.Close()
				return err
			}
			// Every console this one takes over is named, the person's own other window too; the same web session's one also
			// ends with the reason replaced.
			if in.Kind == hvaccess.KindConsole {
				takes = append(takes, label)
				if web == in.WebSession {
					replaced = append(replaced, sid)
				}
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		if err := checkLimits(ctx, tx, h.id, c.Principal.UserID, h.org, len(replaced)); err != nil {
			return err
		}
		if in.Credential.SavedID != nil {
			g := uuid.New()
			if _, err := tx.Exec(ctx, `INSERT INTO remote_grants (id, launch_hash, session_id, user_id, device_id, organization_id, site_id, kind, launch_expires_at, source_ip)
				VALUES ($1, $2, $3, $4, $5, $6, $7, $8, now(), $9)`, g, hashText(g.String()+id.String()), in.WebSession, c.Principal.UserID, cred.device, cred.org, cred.site,
				"hyperv_"+in.Kind, nullAddr(c.Actor.SourceIP)); err != nil {
				return err
			}
			grant = &g
		}
		if _, err := tx.Exec(ctx, `INSERT INTO hyperv_relay_sessions (id, organization_id, site_id, device_id, vm_id, vm_name, kind, state, operator_id, web_session_id, grant_id,
				credential_mode, purpose, guest_address, guest_port, source_address, ticket_hash, agent_token_hash, created_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, 'pending', $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, now())`,
			id, h.org, h.site, h.id, o.vmID, v.name, in.Kind, c.Principal.UserID, in.WebSession, grant, row.CredentialMode, in.Kind, row.GuestAddress, row.GuestPort,
			addrText(c.Actor.SourceIP), ticketHash, tokenHash); err != nil {
			return err
		}
		return s.writeAudit(ctx, tx, c.Actor, openAction(in.Kind), audit.Success, row, h.name, map[string]any{"sourceAddress": addrText(c.Actor.SourceIP), "takesOver": len(takes)})
	})
	if err != nil {
		if ae, ok := apperr.As(err); ok && ae.Code == "relay_limit" || ok && ae.Code == "vm_busy" {
			s.denied(ctx, c, h, in.Kind, o.vmID, ae.Code, nil)
		}
		return nil, err
	}
	for _, old := range replaced {
		s.endByID(ctx, old, hvaccess.CloseReplaced)
	}
	l := s.register(row, h.name, in.WebSession, clip, in.Size.Width, in.Size.Height, in.DPI)
	if in.Kind == hvaccess.KindConsole && !in.Basic {
		l.enhanced = s.hostEnhanced(ctx, h.id, o.vmID)
	}
	mode := ""
	if in.Kind == hvaccess.KindConsole {
		mode = ModeBasic
		if l.enhanced {
			mode = ModeEnhanced
		}
	}
	// The credential is opened now, so that a refusal is an answer to this request, and held in memory until the handshake.
	held := &heldCreds{domain: in.Credential.Domain, username: in.Credential.Username, password: pw}
	if in.Credential.SavedID != nil {
		op, err := s.creds.OpenForHyperv(ctx, rdpcreds.HypervUse{Purpose: in.Kind, VMID: o.vmID, Use: rdpcreds.Use{
			CredentialID: *in.Credential.SavedID, Session: in.WebSession, Grant: *grant, User: c.Principal.UserID, Organization: cred.org, Site: cred.site,
			Device: cred.device, ClientIP: addrText(c.Actor.SourceIP)}})
		if err != nil {
			s.end(l, "credential_refused")
			if errors.Is(err, rdpcreds.ErrRefused) {
				return nil, apperr.Forbidden()
			}
			return nil, err
		}
		held = &heldCreds{domain: op.Domain, username: op.Username, password: op.Password}
	}
	transferred = true
	t := s.timings(ctx)
	if in.Credential.Temporary {
		// The agent makes the account and sends its name and password in the stream's account frame, before ready.
		held.password.Zero()
	} else {
		l.hold(held, time.Duration(hvaccess.LimitCredentialHoldSeconds)*time.Second)
	}
	params := relayOpenParams(id, in.Kind, o.vmID, o.addr, o.port, token, in.Credential.Temporary, int(t.max/time.Second))
	l.jobPushed.Store(true)
	if err := s.jobs.Start(ctx, c, h.id, hvaccess.ActionRelayOpen, params); err != nil {
		reason := "start_failed"
		if ae, ok := apperr.As(err); ok && len(ae.Code) <= 40 {
			reason = ae.Code
		}
		s.end(l, reason)
		return nil, err
	}
	return &OpenResult{SessionID: id, StreamPath: StreamPath(id), Ticket: ticket, ExpiresAt: now.Add(hvaccess.LimitTicketSeconds * time.Second),
		TakesOver: append([]string{}, takes...), HardEndsAt: now.Add(t.max), IdleMinutes: int(t.idle / time.Minute), Mode: mode}, nil
}

// autoCredential chooses the account of an automatic open: the saved account that resolves for the host (a console) or the
// linked guest (a remote desktop session), else a console's temporary account, else credential_needed. Choosing is not
// secret and is not audited; using the saved account is, as always.
func (s *Service) autoCredential(ctx context.Context, c access.Caller, in OpenInput, h *hostRow, linked bool, guest *hostRow) (OpenInput, error) {
	in.Credential.Auto = false
	var target *hostRow
	purpose := rdpcreds.AccountGuest
	if in.Kind == hvaccess.KindConsole {
		target, purpose = h, rdpcreds.AccountHost
	} else if linked {
		target = guest
	}
	if r, ok := s.creds.(Resolver); ok && target != nil {
		list, err := r.Resolve(ctx, c, target.id, purpose)
		if err != nil {
			if ae, ok := apperr.As(err); !ok || ae.Kind != apperr.KindNotFound {
				return in, err
			}
		} else if len(list) > 0 {
			id := list[0].ID
			in.Credential.SavedID = &id
			return in, nil
		}
	}
	if in.Kind == hvaccess.KindConsole && !in.Credential.NoTemporary {
		in.Credential.Temporary = true
		return in, nil
	}
	return in, Refusal("credential_needed")
}

// credDevice is the device whose saved credentials a session may use, with its organization and site.
type credDevice struct {
	device, org, site uuid.UUID
}

// checkCredential says which device's saved credential a session may name: the host's for a console, the linked guest's
// for a guest RDP session. A typed credential names none.
func (s *Service) checkCredential(in OpenInput, h *hostRow, linked bool, guest *hostRow) (credDevice, error) {
	if in.Credential.SavedID == nil {
		return credDevice{}, nil
	}
	if in.Kind == hvaccess.KindGuestRDP {
		if !linked || guest == nil {
			return credDevice{}, apperr.Invalid("credential", "This virtual machine is not linked to a computer, so it has no saved credentials. Type the account.")
		}
		return credDevice{guest.id, guest.org, guest.site}, nil
	}
	return credDevice{h.id, h.org, h.site}, nil
}

func addrOrEmpty(a netip.Addr) string {
	if !a.IsValid() {
		return ""
	}
	return a.String()
}

func addrText(a netip.Addr) string {
	if !a.IsValid() {
		return ""
	}
	return a.String()
}

func nullAddr(a netip.Addr) *string {
	if !a.IsValid() {
		return nil
	}
	t := a.String()
	return &t
}

// guestDevice finds the linked guest device as the caller sees it. A device the caller cannot see is not found.
func (s *Service) guestDevice(ctx context.Context, c access.Caller, id uuid.UUID) (*hostRow, error) {
	var g hostRow
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id, site_id, name, platform = 'linux' FROM devices WHERE id = $1`, id).Scan(&g.id, &g.org, &g.site, &g.name, &g.linux)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return &g, err
}

// checkLimits counts the open and pending sessions against the limits of the host, the operator, the organization and the
// server. replaced sessions are about to be closed and do not count.
func checkLimits(ctx context.Context, tx pgx.Tx, host, operator, org uuid.UUID, replaced int) error {
	var onHost, byOperator, inOrg, total int
	err := tx.QueryRow(ctx, `SELECT count(*) FILTER (WHERE device_id = $1), count(*) FILTER (WHERE operator_id = $2),
		count(*) FILTER (WHERE organization_id = $3), count(*) FROM hyperv_relay_sessions WHERE state <> 'closed'`, host, operator, org).Scan(&onHost, &byOperator, &inOrg, &total)
	if err != nil {
		return err
	}
	if onHost-replaced >= hvaccess.LimitRelaysPerHost || byOperator-replaced >= hvaccess.LimitSessionsPerOperator ||
		inOrg-replaced >= hvaccess.LimitSessionsPerOrganization || total-replaced >= hvaccess.LimitSessionsPerServer {
		return Refusal("relay_limit")
	}
	return nil
}

// authorize is the check an open and a .rdp download share: the caller's rights at the host's site (and, for a console,
// hyperv.console), the VM in the host's inventory and in a state that can be reached, and, when the VM is linked to a
// device, the caller's remote desktop right on that device too. A VM or linked guest the caller has no standing on is
// not found. On a refusal worth auditing the code comes back with the error.
func (s *Service) authorize(ctx context.Context, c access.Caller, h *hostRow, kind, vmID string) (v *vm, guest *hostRow, linked bool, code string, err error) {
	site := rbac.Site(h.org, h.site)
	if !c.Can(rbac.PermRemoteDesktop, site) || (kind == hvaccess.KindConsole && !c.Can(rbac.PermHyperVConsole, site)) {
		return nil, nil, false, "forbidden", apperr.Forbidden()
	}
	if v, err = s.inventoryVM(ctx, h.id, vmID); err != nil {
		return nil, nil, false, "", err
	}
	// The state comes first: an Off or Saved VM is refused with its own code whatever the guest link says.
	if rc, ok := stateRefusal(v.state); !ok {
		if rc == "vm_not_running" {
			return nil, nil, false, rc, notRunningRefusal(v, s.now())
		}
		return nil, nil, false, rc, Refusal(rc)
	}
	gid, linked, err := s.guests.LinkedGuest(ctx, h.id, vmID)
	if err != nil {
		// A guest link that cannot be read must not be skipped (the linked computer's rights decide too), and must not
		// surface as a bare server error: the operator gets a clear refusal and the cause goes to the log.
		s.log.ErrorContext(ctx, "hyperv relay: guest link lookup failed", "host", h.id, "vm", vmID, "error", err)
		return nil, nil, false, "guest_lookup_failed", apperr.Unavailable("guest_lookup_failed", "EasyRMM could not check this virtual machine's computer link. Try again in a moment.")
	}
	if linked {
		g, err := s.guestDevice(ctx, c, gid)
		if err != nil || !c.Can(rbac.PermRemoteDesktop, rbac.Site(g.org, g.site)) || !devscope.Allowed(g.org) {
			return nil, nil, false, "not_found", apperr.NotFound()
		}
		guest = g
	}
	return v, guest, linked, "", nil
}

func apperrNotFound(err error) bool { return errors.Is(err, apperr.ErrNotFound) }
