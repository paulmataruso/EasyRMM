package relay

// The native front end (ADR-0107): the operator downloads a signed .rdp file whose one-time token names one session, and opens
// it in their own Remote Desktop app. The server's gateway (server/internal/rdgw) redeems the token through this file's
// broker (native_broker.go) and joins the client to the host agent's stream.
//
// What this file keeps:
//   - The token is 256 bits from crypto/rand, stored as a SHA-256 hash, valid for rdgw.token_seconds (120 by default), single
//     use, and bound to the person, their web session, the session row and its target. It leaves the server once, in the
//     answer to the download, and is never in a URL, a log, an audit row or an error.
//   - A refusal at the download is audited with its code; a console's one-time password is returned once, to the person who
//     asked, and zeroed after the write.
//   - A person who may not see a computer, a host or a VM gets "not found".

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/netip"
	"strconv"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/time/rate"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Principals loads a user's permissions, for a request that comes with no console sign-in: the gateway's tunnel.
type Principals interface {
	LoadPrincipal(ctx context.Context, userID uuid.UUID) (*rbac.Principal, error)
}

// ModuleGate says whether a module is on for a site and the organization is in the development scope (modules.Service.Allowed).
type ModuleGate interface {
	Allowed(ctx context.Context, org, site uuid.UUID, m modules.Module) bool
}

// NativeConfig is what the native front end is wired with.
type NativeConfig struct {
	// Modules gates a console and a guest RDP file on the Hyper-V module. A computer's own remote desktop has no module toggle.
	Modules ModuleGate
	// Gateway names the server for the file's gatewayhostname: the trusted web name, or a refusal code (gateway_name_missing,
	// ip_only) when there is none.
	Gateway func(ctx context.Context) (name, refusal string)
	// Files builds the file; nil writes the unsigned default.
	Files FileBuilder
	// Principals and ScopeOf rebuild the person's access.Caller at the tunnel (auth.Service.LoadPrincipal and auth.DataScope).
	Principals Principals
	ScopeOf    func(*rbac.Principal) database.Scope
}

// nativeState is the service's memory for the native front end.
type nativeState struct {
	cfg   NativeConfig
	armed armedCache

	mu       sync.Mutex
	mint     map[uuid.UUID]*rate.Limiter // per person
	used     map[[32]byte]usedToken
	unknown  map[AddrKey]time.Time // when an unknown token from a key was last audited
	unknownN map[AddrKey]int
}

// usedToken remembers a redeemed token's session, so a second use is told apart from an unknown token and audited with its session.
type usedToken struct {
	session uuid.UUID
	until   time.Time
}

// WithNative wires the native front end. Without it every native download answers that the gateway is off.
func (s *Service) WithNative(cfg NativeConfig) *Service {
	s.native.cfg = cfg
	if s.native.cfg.Files == nil {
		s.native.cfg.Files = DefaultFileBuilder
	}
	return s
}

// mintBurst and mintPerMinute bound how many files one person may download: the token is cheap to make and each one arms the gateway.
const (
	mintBurst     = 6
	mintPerMinute = 6
)

func (s *Service) mintAllowed(user uuid.UUID) (bool, time.Duration) {
	s.native.mu.Lock()
	defer s.native.mu.Unlock()
	if s.native.mint == nil {
		s.native.mint = map[uuid.UUID]*rate.Limiter{}
	}
	if len(s.native.mint) > 10000 {
		clear(s.native.mint)
	}
	l := s.native.mint[user]
	if l == nil {
		l = rate.NewLimiter(rate.Limit(float64(mintPerMinute)/60), mintBurst)
		s.native.mint[user] = l
	}
	r := l.ReserveN(s.now(), 1)
	if !r.OK() {
		return false, time.Minute
	}
	if d := r.DelayFrom(s.now()); d > 0 {
		r.CancelAt(s.now())
		return false, d
	}
	return true, 0
}

// newGatewayToken makes a token: the prefix and 43 base64url characters of 32 random bytes.
func newGatewayToken() (text string, hash []byte, err error) {
	b := make([]byte, 32)
	if _, err = rand.Read(b); err != nil {
		return "", nil, err
	}
	text = hvaccess.TokenPrefix + base64.RawURLEncoding.EncodeToString(b)
	return text, hashText(text), nil
}

// validToken says a text has exactly the token's form: the prefix, 43 characters of the base64url alphabet.
func validToken(t string) bool {
	if len(t) != hvaccess.TokenChars || t[:len(hvaccess.TokenPrefix)] != hvaccess.TokenPrefix {
		return false
	}
	for _, c := range []byte(t[len(hvaccess.TokenPrefix):]) {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_' {
			continue
		}
		return false
	}
	return true
}

// NativeInput is a request to download a file. Host is the Hyper-V host for a console or guest RDP, and the device itself for a
// device's own remote desktop.
type NativeInput struct {
	Host       uuid.UUID `json:"-"`
	VMID       string    `json:"-"`
	WebSession uuid.UUID `json:"-"`
	Kind       string    `json:"kind"`
	// Address and Port name the guest for a guest_rdp file, as in an open.
	Address string `json:"address"`
	Port    int    `json:"port"`
	Confirm string `json:"confirm"`
	// Temporary asks for a console's temporary host account (A8) and its one-time password.
	Temporary bool `json:"temporary"`
}

// NativeResult is the answer to a download. Password is a console's one-time password; it is not in the JSON the struct marshals
// to (a Secret writes "***"): Encode writes it once.
type NativeResult struct {
	SessionID uuid.UUID `json:"sessionId"`
	RDPFile   string    `json:"rdpFile"`
	FileName  string    `json:"fileName"`
	Label     string    `json:"label"`
	ExpiresAt time.Time `json:"expiresAt"`
	// EndsAt is the latest the session can last: its longest time, or the sign-in's absolute expiry, whichever is first.
	EndsAt time.Time `json:"endsAt"`
	// Account is the temporary account's name, when the console has one.
	Account   string          `json:"account,omitempty"`
	TakesOver []string        `json:"takesOver"`
	Password  hvaccess.Secret `json:"-"`
}

// Encode writes the answer as JSON with the one-time password in it. The caller writes the bytes, then zeroes them and the
// result (Zero); nothing else ever holds the password as text.
func (r *NativeResult) Encode() ([]byte, error) {
	body, err := json.Marshal(r)
	if err != nil {
		return nil, err
	}
	if len(r.Password) == 0 {
		return body, nil
	}
	out := make([]byte, 0, len(body)+len(r.Password)+32)
	out = append(out, body[:len(body)-1]...)
	out = append(out, `,"password":`...)
	out = appendJSONBytes(out, r.Password)
	out = append(out, '}')
	clear(body)
	return out, nil
}

// Zero overwrites the password.
func (r *NativeResult) Zero() { r.Password.Zero() }

// appendJSONBytes appends a JSON string for b, escaping what JSON requires, without making a string of it.
func appendJSONBytes(out, b []byte) []byte {
	const hex = "0123456789abcdef"
	out = append(out, '"')
	for _, c := range b {
		switch {
		case c == '"' || c == '\\':
			out = append(out, '\\', c)
		case c < 0x20 || c == 0x7f || c == '<' || c == '>' || c == '&':
			out = append(out, '\\', 'u', '0', '0', hex[c>>4], hex[c&15])
		default:
			out = append(out, c)
		}
	}
	return append(out, '"')
}

// nativeTarget is what a download resolved: the host (or device), and what the kind adds.
type nativeTarget struct {
	h        *hostRow
	vmID     string
	vmName   string
	name     string // what the label is made from
	labelID  string // the ID the label takes its 8 hex digits from
	guest    *hostRow
	linked   bool
	addr     netip.Addr
	port     int
	clip     bool
	tempOK   bool
	tempWhy  string // when a temporary account is asked for and cannot be, the refusal
	account  bool
	hardSecs int
}

// deviceHost finds a Windows device the caller may open a remote desktop on: in the caller's scope, in the development scope,
// with the right at its site. A device the caller cannot see is not found; one they can see but not use is forbidden.
func (s *Service) deviceHost(ctx context.Context, c access.Caller, id uuid.UUID) (*hostRow, error) {
	if c.Principal == nil && !c.IsSystem() {
		return nil, apperr.Forbidden()
	}
	var h hostRow
	var platform string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id, site_id, name, platform, `+acceptsExpr+` ARRAY[$2]::text[]
			FROM devices WHERE id = $1`, id, hvaccess.CapabilityRDPRelay).Scan(&h.id, &h.org, &h.site, &h.name, &platform, &h.rdpCapable)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if platform != "windows" || !devscope.Allowed(h.org) || !c.Can(rbac.PermDeviceView, rbac.Site(h.org, h.site)) {
		return nil, apperr.NotFound()
	}
	return &h, nil
}

// gatewayName is the name for the file, or the refusal.
func (s *Service) gatewayName(ctx context.Context) (string, error) {
	if s.native.cfg.Gateway == nil {
		return "", Refusal("gateway_name_missing")
	}
	name, code := s.native.cfg.Gateway(ctx)
	if code != "" {
		return "", Refusal(code)
	}
	if name == "" {
		return "", Refusal("gateway_name_missing")
	}
	return name, nil
}

// nativeAllowed is the checks of the two switches (the platform's and the organization's) and the gateway's name.
func (s *Service) nativeAllowed(ctx context.Context, org uuid.UUID) (gateway string, set OrgNative, st NativeSettings, code string, err error) {
	if st, err = s.NativeSettings(ctx); err != nil {
		return "", OrgNative{}, st, "", err
	}
	if !st.Enabled {
		return "", OrgNative{}, st, "gateway_off", Refusal("gateway_off")
	}
	if set, err = s.OrgNative(ctx, org); err != nil {
		return "", set, st, "", err
	}
	if !set.Enabled {
		return "", set, st, "native_off", Refusal("native_off")
	}
	if gateway, err = s.gatewayName(ctx); err != nil {
		ae, _ := apperr.As(err)
		return "", set, st, ae.Code, err
	}
	return gateway, set, st, "", nil
}

// resolveNative checks that the caller may download a file for the input's target, and says what it is. The refusals are the
// open's: the same rights, the same codes. A target the caller has no standing on is not found.
func (s *Service) resolveNative(ctx context.Context, c access.Caller, in NativeInput) (*nativeTarget, string, error) {
	t := &nativeTarget{}
	switch in.Kind {
	case hvaccess.KindDeviceRDP:
		if in.VMID != "" || in.Address != "" || in.Port != 0 || in.Temporary {
			return nil, "", apperr.Invalid("kind", "A computer's own remote desktop names no virtual machine, address or port.")
		}
		h, err := s.deviceHost(ctx, c, in.Host)
		if err != nil {
			return nil, "", err
		}
		t.h, t.name, t.labelID, t.port = h, h.name, h.id.String(), hvaccess.DeviceRDPPort
		if !c.Can(rbac.PermRemoteDesktop, rbac.Site(h.org, h.site)) {
			return t, "forbidden", apperr.Forbidden()
		}
		if !h.rdpCapable {
			return t, "agent_too_old", Refusal("agent_too_old")
		}
		return t, "", nil
	case hvaccess.KindConsole, hvaccess.KindGuestRDP:
	default:
		return nil, "", apperr.Invalid("kind", "Choose a console, a remote desktop session or a computer.")
	}
	f := apperr.Fields{}
	vmID, ok := normGUID(in.VMID)
	f.Check(ok, "vmId", "Send the virtual machine's ID.")
	if in.Kind == hvaccess.KindConsole {
		f.Check(in.Address == "" && in.Port == 0, "address", "A console has no address or port.")
	} else {
		f.Check(!in.Temporary, "temporary", "A temporary account is for a console only.")
		addr, err := ParseGuestAddress(in.Address)
		f.Check(err == nil, "address", "Choose one of the addresses the host can see for this virtual machine.")
		t.addr, t.port = addr, in.Port
		if t.port == 0 {
			t.port = hvaccess.GuestRDPDefaultPort
		}
		f.Check(t.port >= 1 && t.port <= 65535 && t.port != hvaccess.ConsolePort, "port", "Use a port from 1 to 65535 other than 2179.")
		if t.port != hvaccess.GuestRDPDefaultPort && t.port >= 1 && t.port <= 65535 {
			f.Check(in.Confirm == "port:"+strconv.Itoa(t.port), "confirm", "Confirm the port by sending exactly: port:"+strconv.Itoa(t.port))
		}
	}
	if err := f.Err(); err != nil {
		return nil, "", err
	}
	h, err := s.host(ctx, c, in.Host)
	if err != nil {
		return nil, "", err
	}
	t.h, t.vmID = h, vmID
	if s.native.cfg.Modules != nil && !s.native.cfg.Modules.Allowed(ctx, h.org, h.site, modules.HyperV) {
		return nil, "", apperr.NotFound() // the module is off for this site: the host's VMs are not there to open
	}
	if !h.relayCapable {
		return t, "agent_too_old", Refusal("agent_too_old")
	}
	v, guest, linked, code, err := s.authorize(ctx, c, h, in.Kind, vmID)
	if err != nil {
		return t, code, err
	}
	t.vmName, t.name, t.labelID, t.guest, t.linked = v.name, v.name, vmID, guest, linked
	if in.Temporary && !h.accountCapable {
		return t, "agent_too_old", Refusal("agent_too_old")
	}
	if in.Kind == hvaccess.KindGuestRDP {
		if err := s.checkGuestTarget(ctx, h.id, vmID, t.addr); err != nil {
			if ae, ok := apperr.As(err); ok && ae.Code != "" {
				return t, ae.Code, err
			}
			return t, "", err
		}
	}
	return t, "", nil
}

// OpenNative is the download: it checks who may, writes the row, makes the token and arms the gateway, and answers the file.
// For a console with a temporary account the host's agent makes the account now and its password comes back in the answer.
// The caller has passed step-up and has the session's ID (an API key has none).
func (s *Service) OpenNative(ctx context.Context, c access.Caller, in NativeInput) (*NativeResult, error) {
	if c.Principal == nil || c.IsSystem() || in.WebSession == uuid.Nil {
		return nil, apperr.Forbidden()
	}
	t, code, err := s.resolveNative(ctx, c, in)
	if err != nil {
		if t != nil && t.h != nil && code != "" {
			s.denied(ctx, c, t.h, in.Kind, t.vmID, code, nil)
		}
		return nil, err
	}
	h := t.h
	deny := func(code string, err error) (*NativeResult, error) {
		s.denied(ctx, c, h, in.Kind, t.vmID, code, nil)
		return nil, err
	}
	gateway, set, st, code, err := s.nativeAllowed(ctx, h.org)
	if err != nil {
		if code != "" {
			return deny(code, err)
		}
		return nil, err
	}
	if in.Temporary && !set.ConsolePassword {
		return deny("native_off", apperr.Invalid("temporary", "This organization does not allow a temporary account for the Remote Desktop app. Use a host account."))
	}
	// The limit counts the files that would be made: a request that was refused above made none and arms nothing.
	if ok, wait := s.mintAllowed(c.Principal.UserID); !ok {
		return nil, apperr.TooMany("rate_limited", "Too many files in a short time. Wait a moment and try again.", wait)
	}
	if in.Kind != hvaccess.KindConsole {
		if t.clip, err = s.GuestClipboard(ctx, h.org); err != nil {
			return nil, err
		}
	}
	token, tokenHash, err := newGatewayToken()
	if err != nil {
		return nil, err
	}
	id := uuid.New()
	now := s.now()
	ttl := time.Duration(st.TokenSeconds) * time.Second
	mode := hvaccess.CredentialModeTyped
	if in.Temporary {
		mode = hvaccess.CredentialModeTemporary
	}
	row := &Session{ID: id, OrganizationID: h.org, SiteID: h.site, DeviceID: h.id, VMID: t.vmID, VMName: t.vmName, Kind: in.Kind, State: hvaccess.RelayStatePending,
		OperatorID: c.Principal.UserID, Operator: c.Actor.Label, CredentialMode: mode, CreatedAt: now, Mine: true, Front: hvaccess.FrontNative}
	if in.Kind == hvaccess.KindGuestRDP {
		a, p := t.addr.String(), t.port
		row.GuestAddress, row.GuestPort = &a, &p
	}
	var vm *string
	if t.vmID != "" {
		vm = &t.vmID
	}
	var takes []string
	var replaced []uuid.UUID
	var sessionEnds time.Time
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "hvrelay:"+h.id.String()); err != nil {
			return err
		}
		if t.vmID != "" {
			busy, err := vmBusy(ctx, tx, h.id, t.vmID)
			if err != nil {
				return err
			}
			if busy {
				return Refusal("vm_busy")
			}
		}
		rows, err := tx.Query(ctx, `SELECT id, web_session_id, coalesce((SELECT email FROM users WHERE id = operator_id), '') FROM hyperv_relay_sessions
			WHERE device_id = $1 AND vm_id IS NOT DISTINCT FROM $2::text AND kind = $3 AND state <> 'closed'`, h.id, vm, in.Kind)
		if err != nil {
			return err
		}
		for rows.Next() {
			var sid, web uuid.UUID
			var label string
			if err := rows.Scan(&sid, &web, &label); err != nil {
				rows.Close()
				return err
			}
			// A second console on a VM takes over the first, as in an open, and the answer names whose it takes.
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
		if err := tx.QueryRow(ctx, `SELECT expires_at FROM sessions WHERE id = $1 AND user_id = $2 AND revoked_at IS NULL`, in.WebSession, c.Principal.UserID).Scan(&sessionEnds); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return apperr.Forbidden()
			}
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO hyperv_relay_sessions (id, organization_id, site_id, device_id, vm_id, vm_name, kind, state, operator_id, web_session_id,
				credential_mode, purpose, guest_address, guest_port, source_address, front, gateway_token_hash, gateway_expires_at, download_address, created_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, 'pending', $8, $9, $10, $7, $11, $12, $13, 'native', $14, now() + make_interval(secs => $15), $13, now())`,
			id, h.org, h.site, h.id, vm, t.vmName, in.Kind, c.Principal.UserID, in.WebSession, mode, row.GuestAddress, row.GuestPort,
			addrText(c.Actor.SourceIP), tokenHash, ttl.Seconds()); err != nil {
			return err
		}
		return s.writeAudit(ctx, tx, c.Actor, openAction(in.Kind), audit.Success, row, h.name, map[string]any{
			"sourceAddress": addrText(c.Actor.SourceIP), "takesOver": len(takes), "expiresInSeconds": int(ttl.Seconds()), "temporaryAccount": in.Temporary})
	})
	if err != nil {
		if ae, ok := apperr.As(err); ok && (ae.Code == "relay_limit" || ae.Code == "vm_busy") {
			s.denied(ctx, c, h, in.Kind, t.vmID, ae.Code, nil)
		}
		return nil, err
	}
	for _, old := range replaced {
		s.endByID(ctx, old, hvaccess.CloseReplaced)
	}
	s.native.armed.reset()
	l := s.register(row, h.name, in.WebSession, t.clip, 0, 0, 0)
	tm := s.timings(ctx)
	res := &NativeResult{SessionID: id, ExpiresAt: now.Add(ttl), TakesOver: append([]string{}, takes...)}
	res.EndsAt = now.Add(tm.max)
	if sessionEnds.Before(res.EndsAt) {
		res.EndsAt = sessionEnds
	}
	username := ""
	if in.Temporary {
		// The host's agent makes the account now, so its password can come back in this answer. Its stream stays up, answering
		// the server's pings, until the client attaches.
		var pw hvaccess.Secret
		if username, pw, err = s.earlyAccount(ctx, c, l, t, int(tm.max/time.Second)); err != nil {
			pw.Zero()
			return nil, err
		}
		res.Account, res.Password = username, pw
	}
	res.Label = Label(t.name, t.labelID)
	var file []byte
	res.FileName, file, err = s.native.cfg.Files(FileInput{Kind: in.Kind, Label: res.Label, Gateway: gateway, Token: token, Clipboard: t.clip,
		VMID: t.vmID, Username: hostUsername(t, username), Now: now})
	if err != nil {
		res.Zero()
		s.end(l, "start_failed")
		return nil, err
	}
	res.RDPFile = string(file)
	clear(file)
	return res, nil
}

// hostUsername is the account name for the file: the host's name and the temporary account's.
func hostUsername(t *nativeTarget, account string) string {
	if account == "" {
		return ""
	}
	return t.h.name + `\` + account
}
