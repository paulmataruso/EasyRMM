package relay

// The download of the native front end (ADR-0107): the operator downloads a signed .rdp file whose one-time token names one
// session, and opens it in their own Remote Desktop app. This file is the token and the answer; the session's row and its
// lifecycle are front_native.go's (OpenNative, RedeemNative, Attach), and the broker the gateway calls is native_broker.go.
//
// What it keeps:
//   - The token is 256 bits from crypto/rand, stored as a SHA-256 hash, valid for rdgw.token_seconds (120 by default), single
//     use but for the reconnect of a lost tunnel (front_reconnect.go), and bound to the person, their web session, the session row and its target. It leaves the server once, in the
//     answer to the download, and is never in a URL, a log, an audit row or an error.
//   - A console's one-time password is returned once, to the person who asked, and zeroed after the write.
//   - A person who may not see a computer, a host or a VM gets "not found".

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/time/rate"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rdgw"
)

// ModuleGate says whether a module is on for a site and the organization is in the development scope (modules.Service.Allowed).
type ModuleGate interface {
	Allowed(ctx context.Context, org, site uuid.UUID, m modules.Module) bool
}

// NativeConfig is what the download and the broker are wired with.
type NativeConfig struct {
	// Modules gates a console and a guest RDP file on the Hyper-V module. A computer's own remote desktop has no module toggle.
	Modules ModuleGate
	// Gateway names the server for the file's gatewayhostname: the trusted web name, or a refusal code (gateway_name_missing,
	// ip_only) when there is none.
	Gateway func(ctx context.Context) (name, refusal string)
	// Files builds the file; nil writes the unsigned default.
	Files FileBuilder
}

// nativeState is the service's memory for the download and the broker.
type nativeState struct {
	cfg   NativeConfig
	armed armedCache

	mu   sync.Mutex
	mint map[uuid.UUID]*rate.Limiter // per person
	// tickets are the tokens that opened a tunnel: the reconnects each may still make (front_reconnect.go).
	tickets  *rdgw.Tickets[ticketData]
	unknown  map[AddrKey]time.Time // when an unknown token from a key was last audited
	unknownN map[AddrKey]int
}

// WithNative wires the download and the broker. Without it every download answers that the gateway has no name.
func (s *Service) WithNative(cfg NativeConfig) *Service {
	s.native.cfg = cfg
	if s.native.cfg.Files == nil {
		s.native.cfg.Files = DefaultFileBuilder
	}
	return s
}

// mintBurst and mintPerMinute bound how many files one person may download: each one arms the gateway.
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

// DownloadInput is a request to download a file. Host is the Hyper-V host for a console or guest RDP, and the device itself for
// a device's own remote desktop.
type DownloadInput struct {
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
	// RDPFile is the file as it must be saved: UTF-16LE with a byte order mark (base64 in the JSON). Save it as it is, as FileType.
	RDPFile   []byte    `json:"rdpFile"`
	FileType  string    `json:"fileContentType"`
	FileName  string    `json:"fileName"`
	Label     string    `json:"label"`
	ExpiresAt time.Time `json:"expiresAt"`
	// EndsAt is the latest the session can last: its longest time, or the sign-in's absolute expiry, whichever is first.
	EndsAt time.Time `json:"endsAt"`
	// Account is the temporary account's name, when the console has one.
	Account  string          `json:"account,omitempty"`
	Password hvaccess.Secret `json:"-"`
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
	// The sizes are bounded, so the capacity cannot overflow; an exact capacity keeps the password from being copied on growth.
	if len(body) > 1<<20 || len(r.Password) > 1<<16 {
		return nil, errors.New("relay: the native answer is too large")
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

// Download is the download: it checks who may, writes the row (OpenNative), makes the token and arms the gateway, and answers
// the file. For a console with a temporary account the host's agent makes the account now and its password comes back in the
// answer. The caller has passed step-up and has the session's ID (an API key has none).
func (s *Service) Download(ctx context.Context, c access.Caller, in DownloadInput) (*NativeResult, error) {
	if c.Principal == nil || c.IsSystem() || in.WebSession == uuid.Nil {
		return nil, apperr.Forbidden()
	}
	if in.Kind != hvaccess.KindDeviceRDP && in.Kind != hvaccess.KindConsole && in.Kind != hvaccess.KindGuestRDP {
		return nil, apperr.Invalid("kind", "Choose a console, a remote desktop session or a computer.")
	}
	if in.Temporary && in.Kind != hvaccess.KindConsole {
		return nil, apperr.Invalid("temporary", "A temporary account is for a console only.")
	}
	if in.Kind == hvaccess.KindDeviceRDP && (in.VMID != "" || in.Address != "" || in.Port != 0) {
		return nil, apperr.Invalid("kind", "A computer's own remote desktop names no virtual machine, address or port.")
	}
	gateway, err := s.gatewayName(ctx)
	if err != nil {
		return nil, err
	}
	if in.Kind != hvaccess.KindDeviceRDP {
		// A console and a guest RDP file need the Hyper-V module on for the host's site; the host is not found otherwise.
		h, err := s.host(ctx, c, in.Host)
		if err != nil {
			return nil, err
		}
		if s.native.cfg.Modules != nil && !s.native.cfg.Modules.Allowed(ctx, h.org, h.site, modules.HyperV) {
			return nil, apperr.NotFound()
		}
		if in.Temporary {
			set, err := s.OrgNative(ctx, h.org)
			if err != nil {
				return nil, err
			}
			if !set.ConsolePassword {
				s.denied(ctx, c, h, in.Kind, in.VMID, "native_off", nil)
				return nil, apperr.Invalid("temporary", "This organization does not allow a temporary account for the Remote Desktop app. Use a host account.")
			}
			if !h.accountCapable {
				s.denied(ctx, c, h, in.Kind, in.VMID, "agent_too_old", nil)
				return nil, Refusal("agent_too_old")
			}
		}
	}
	// The token is bound to the caller's own web session, which must be live: a session that is not theirs, or is revoked, is refused.
	var live bool
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM sessions WHERE id = $1 AND user_id = $2 AND revoked_at IS NULL AND expires_at > $3)`,
			in.WebSession, c.Principal.UserID, s.now()).Scan(&live)
	}); err != nil {
		return nil, err
	}
	if !live {
		return nil, apperr.Forbidden()
	}
	// The limit counts the downloads that get as far as a row.
	if ok, wait := s.mintAllowed(c.Principal.UserID); !ok {
		return nil, apperr.TooMany("rate_limited", "Too many files in a short time. Wait a moment and try again.", wait)
	}
	st, err := s.NativeSettings(ctx)
	if err != nil {
		return nil, err
	}
	token, tokenHash, err := newGatewayToken()
	if err != nil {
		return nil, err
	}
	ttl := time.Duration(st.TokenSeconds) * time.Second
	opened, err := s.OpenNative(ctx, c, NativeInput{Host: in.Host, VMID: in.VMID, Kind: in.Kind, Address: in.Address, Port: in.Port, Confirm: in.Confirm,
		WebSession: in.WebSession, TokenHash: tokenHash, TokenExpires: s.now().Add(ttl), DownloadAddress: addrText(c.Actor.SourceIP), Temporary: in.Temporary})
	if err != nil {
		return nil, err
	}
	s.native.armed.reset()
	res := &NativeResult{SessionID: opened.SessionID, ExpiresAt: opened.ExpiresAt, EndsAt: opened.HardEndsAt}
	var sessionEnds time.Time
	var host string
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `SELECT expires_at FROM sessions WHERE id = $1`, in.WebSession).Scan(&sessionEnds); err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		return tx.QueryRow(ctx, `SELECT name FROM devices WHERE id = $1`, opened.Session.DeviceID).Scan(&host)
	}); err != nil {
		s.endByID(ctx, opened.SessionID, "start_failed")
		return nil, err
	}
	if !sessionEnds.IsZero() && sessionEnds.Before(res.EndsAt) {
		res.EndsAt = sessionEnds
	}
	username := ""
	if in.Temporary {
		// The host's agent makes the account now, so its password can come back in this answer. Its stream stays up, answering
		// the server's pings, until the client attaches.
		var pw hvaccess.Secret
		if username, pw, err = s.earlyAccount(ctx, c, opened); err != nil {
			pw.Zero()
			return nil, err
		}
		res.Account, res.Password = username, pw
	}
	name, id := host, opened.Session.DeviceID.String()
	if in.Kind != hvaccess.KindDeviceRDP {
		name, id = opened.Session.VMName, opened.Session.VMID
	}
	res.Label = Label(name, id)
	clip := false
	if in.Kind != hvaccess.KindConsole {
		if clip, err = s.GuestClipboard(ctx, opened.Session.OrganizationID); err != nil {
			res.Zero()
			return nil, err
		}
	}
	user := ""
	if username != "" {
		user = host + `\` + username
	}
	var file []byte
	res.FileName, file, err = s.native.cfg.Files(FileInput{Kind: in.Kind, Label: res.Label, Gateway: gateway, Token: token, Clipboard: clip,
		VMID: opened.Session.VMID, Username: user, Now: s.now()})
	if err != nil {
		res.Zero()
		s.endByID(ctx, opened.SessionID, "start_failed")
		return nil, err
	}
	res.RDPFile, res.FileType = file, FileContentType
	return res, nil
}

// FileContentType is the media type of a .rdp file.
const FileContentType = "application/x-rdp"

// RDPText is the file's text (for the audit-free checks of tests and for the console's preview).
func (r *NativeResult) RDPText() string { return FileText(r.RDPFile) }
