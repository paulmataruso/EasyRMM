package trmmimport

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// The client reaches the one TRMM address the person typed, over HTTPS, with
// the key in X-API-KEY. It dials through the address policy (package
// addrpolicy): private networks are allowed, since TRMM often runs on the
// MSP's own network, but loopback, link-local, cloud metadata and this server's
// own addresses and names are not. It follows no redirect, keeps no cookie and
// uses no proxy. The key is only ever in the request's header: no error, log
// line or record built here holds it.

// Timeouts: reads answer within ReadTimeout; an install call waits for the
// installer, which TRMM runs with ScriptTimeout, plus a margin.
const (
	ReadTimeout   = 60 * time.Second
	ScriptTimeout = 600
	scriptWait    = (ScriptTimeout + 60) * time.Second
)

// Answer sizes. A computer's detail is about 300 KB (its services and WMI);
// a site's list a few KB a computer.
const (
	maxSmall  = 1 << 20
	maxList   = 64 << 20
	maxDetail = 16 << 20
	maxScript = 8 << 20
)

// HeaderAPIKey is TRMM's header for an API key.
const HeaderAPIKey = "X-API-KEY" //nolint:gosec // a header name, not a credential

// privateNets are the private ranges the import may reach without anyone
// approving them first: RFC 1918, shared address space and unique local IPv6.
var privateNets = []netip.Prefix{
	netip.MustParsePrefix("10.0.0.0/8"), netip.MustParsePrefix("172.16.0.0/12"), netip.MustParsePrefix("192.168.0.0/16"),
	netip.MustParsePrefix("100.64.0.0/10"), netip.MustParsePrefix("fc00::/7"),
}

// ParseAddress checks the address of a TRMM API and returns it as EasyRMM
// keeps it: https://host or https://host:port, the host in lower case. A path,
// a query, a fragment or a user name is refused: EasyRMM builds every path
// itself.
func ParseAddress(raw string) (string, error) {
	raw = strings.TrimSpace(raw)
	field := func(msg string) error { return apperr.Invalid("address", msg) }
	if raw == "" {
		return "", field("Enter the address of TacticalRMM's API, such as https://api.example.com.")
	}
	if len(raw) > 300 {
		return "", field("The address is too long.")
	}
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return "", field("Enter a full address, such as https://api.example.com.")
	}
	if !strings.EqualFold(u.Scheme, "https") {
		return "", field("The address must start with https://. EasyRMM does not send a TacticalRMM key over plain http.")
	}
	if u.User != nil {
		return "", field("The address must not hold a user name or password.")
	}
	if (u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" || u.Opaque != "" || u.ForceQuery {
		return "", field("Enter only the address of TacticalRMM's API, without a path, such as https://api.example.com.")
	}
	host := strings.ToLower(strings.TrimSuffix(u.Hostname(), "."))
	if host == "" || strings.ContainsAny(host, " %/\\'\"") {
		return "", field("The address has no usable host.")
	}
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	if p := u.Port(); p != "" && p != "443" {
		host += ":" + p
	}
	return "https://" + host, nil
}

// CheckKey checks the form of an API key without saying anything about it.
func CheckKey(key string) error {
	if key == "" {
		return apperr.Invalid("key", "Enter the TacticalRMM API key.")
	}
	if len(key) > 200 {
		return apperr.Invalid("key", "The API key is too long.")
	}
	for i := 0; i < len(key); i++ {
		if key[i] < 0x21 || key[i] > 0x7e {
			return apperr.Invalid("key", "The API key holds characters an API key does not.")
		}
	}
	return nil
}

// ParseFingerprint reads a certificate's SHA-256 as people copy it: hex, with
// or without colons or spaces. It returns lower-case hex, or "" for none.
func ParseFingerprint(s string) (string, error) {
	s = strings.NewReplacer(":", "", " ", "", "-", "").Replace(strings.TrimSpace(s))
	if s == "" {
		return "", nil
	}
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != sha256.Size {
		return "", apperr.Invalid("certificateSha256", "Enter the certificate's SHA-256 fingerprint: 64 hexadecimal digits, with or without colons.")
	}
	return hex.EncodeToString(b), nil
}

// Fingerprint is a certificate's SHA-256 as browsers show it: AB:CD:….
func Fingerprint(der []byte) string {
	sum := sha256.Sum256(der)
	return formatFingerprint(hex.EncodeToString(sum[:]))
}

// formatFingerprint writes a SHA-256 in hex as browsers show it.
func formatFingerprint(sumHex string) string {
	h := strings.ToUpper(sumHex)
	out := make([]string, 0, len(h)/2)
	for i := 0; i < len(h); i += 2 {
		out = append(out, h[i:i+2])
	}
	return strings.Join(out, ":")
}

// clientConfig is what one client is made with.
type clientConfig struct {
	address string
	key     string
	pin     string
	env     addrpolicy.Env
	// dial and roots replace the address policy's dialer and the system's
	// trust, for tests only.
	dial  func(ctx context.Context, network, addr string) (net.Conn, error)
	roots *x509.CertPool
}

// Client talks to one TRMM with one key.
type Client struct {
	address string
	key     string
	hc      *http.Client
}

// errPinMismatch is a certificate that is not the one pinned.
type errPinMismatch struct{ got string }

func (e errPinMismatch) Error() string {
	return "the certificate is not the one pinned; its SHA-256 is " + e.got
}

func newClient(cfg clientConfig) (*Client, error) {
	u, err := url.Parse(cfg.address)
	if err != nil || u.Scheme != "https" || u.Host == "" {
		return nil, errors.New("trmmimport: the address is not an https address")
	}
	approved := append(append(append([]netip.Prefix{}, privateNets...), cfg.env.Nets...), cfg.env.Routed...)
	hc, tr, err := addrpolicy.NewClient(addrpolicy.Policy{Mode: addrpolicy.Organization, Approved: approved, Env: cfg.env}, nil)
	if err != nil {
		return nil, err
	}
	if cfg.dial != nil {
		tr.DialContext = cfg.dial
	}
	if cfg.roots != nil {
		tr.TLSClientConfig.RootCAs = cfg.roots
	}
	if cfg.pin != "" {
		pin := cfg.pin
		// The pinned certificate is the only one accepted, whoever signed it:
		// the check below replaces the chain's, it does not skip it.
		tr.TLSClientConfig.InsecureSkipVerify = true //nolint:gosec // VerifyConnection compares the certificate with the pinned SHA-256
		tr.TLSClientConfig.VerifyConnection = func(cs tls.ConnectionState) error {
			if len(cs.PeerCertificates) == 0 {
				return errPinMismatch{got: "none"}
			}
			sum := sha256.Sum256(cs.PeerCertificates[0].Raw)
			if hex.EncodeToString(sum[:]) != pin {
				return errPinMismatch{got: Fingerprint(cs.PeerCertificates[0].Raw)}
			}
			return nil
		}
	}
	hc.Timeout = 0 // each call sets its own deadline: an install waits ten minutes
	hc.Transport = &guard{next: tr, host: u.Host}
	return &Client{address: cfg.address, key: cfg.key, hc: hc}, nil
}

// guard is the last check before a request leaves: the one host, HTTPS, and
// a call of the list. A request that fails it is never sent.
type guard struct {
	next http.RoundTripper
	host string
}

func (g *guard) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.URL.Scheme != "https" || r.URL.Host != g.host || r.URL.User != nil || r.URL.Fragment != "" {
		return nil, errBadCall
	}
	if !allowed(r.Method, r.URL.RequestURI()) {
		return nil, errBadCall
	}
	return g.next.RoundTrip(r)
}

// Error codes of TRMM's answers, as the API returns them.
const (
	CodeUnreachable  = "trmm_unreachable"
	CodeCertificate  = "trmm_certificate_untrusted"
	CodeKeyRefused   = "trmm_key_refused"
	CodeNotFound     = "trmm_not_found"
	CodeRedirect     = "trmm_redirect"
	CodeError        = "trmm_error"
	CodeVersion      = "trmm_version_unsupported"
	CodeBadAnswer    = "trmm_bad_answer"
	CodeAnswerTooBig = "trmm_answer_too_large"
)

func isCode(err error, code string) bool {
	ae, ok := apperr.As(err)
	return ok && ae.Code == code
}

// do makes one call of the list and decodes its JSON answer into out.
func (c *Client) do(ctx context.Context, cl call, body any, out any, limit int64, wait time.Duration) error {
	if cl.method == "" || !allowed(cl.method, cl.target) {
		return errBadCall
	}
	ctx, cancel := context.WithTimeout(ctx, wait)
	defer cancel()
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, cl.method, c.address+cl.target, rd)
	if err != nil {
		return err
	}
	req.Header.Set(HeaderAPIKey, c.key)
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "EasyRMM TacticalRMM import")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		return c.transportError(cl, err)
	}
	defer func() { _ = resp.Body.Close() }()
	switch s := resp.StatusCode; {
	case s >= 300 && s < 400:
		return apperr.Conflict(CodeRedirect, fmt.Sprintf(
			"TacticalRMM answered %s with a redirect (HTTP %d). EasyRMM follows none: give the address TacticalRMM's API answers on.", cl.name, s))
	case s == http.StatusUnauthorized || s == http.StatusForbidden:
		return &apperr.Error{Kind: apperr.KindInvalid, Code: CodeKeyRefused,
			Message: fmt.Sprintf("TacticalRMM refused the key for %s (HTTP %d).", cl.name, s),
			Fields: map[string]string{"key": fmt.Sprintf("TacticalRMM refused this key for %s. Check the key, its expiry and its role's permissions (%s).",
				cl.name, permissionFor(cl))}}
	case s == http.StatusNotFound:
		return apperr.Conflict(CodeNotFound, fmt.Sprintf("TacticalRMM answered %s with HTTP 404: it does not know it.", cl.name))
	case s < 200 || s >= 300:
		return apperr.Unavailable(CodeError, fmt.Sprintf("TacticalRMM answered %s with HTTP %d.", cl.name, s))
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return c.transportError(cl, err)
	}
	if int64(len(b)) > limit {
		return apperr.Unavailable(CodeAnswerTooBig, fmt.Sprintf("TacticalRMM's answer to %s is larger than EasyRMM reads (%d MB).", cl.name, limit>>20))
	}
	if err := json.Unmarshal(b, out); err != nil {
		return apperr.Unavailable(CodeBadAnswer, fmt.Sprintf("TacticalRMM's answer to %s is not the JSON EasyRMM expects.", cl.name))
	}
	return nil
}

// permissionFor names the TRMM permission a call needs (ADR-0123, section 1).
func permissionFor(cl call) string {
	switch {
	case cl.target == "/core/dashinfo/":
		return "any key"
	case cl.target == "/clients/":
		return "List Clients"
	case cl.target == "/clients/sites/":
		return "List Sites"
	case cl.method == http.MethodPost:
		return "Run Script"
	default:
		return "List Agents"
	}
}

// transportError says why a call got no answer, naming the host and the call,
// never the key.
func (c *Client) transportError(cl call, err error) error {
	host := strings.TrimPrefix(c.address, "https://")
	var cve *tls.CertificateVerificationError
	if errors.As(err, &cve) && len(cve.UnverifiedCertificates) > 0 {
		fp := Fingerprint(cve.UnverifiedCertificates[0].Raw)
		return &apperr.Error{Kind: apperr.KindConflict, Code: CodeCertificate,
			Message: "This server does not trust the certificate TacticalRMM showed at " + host + ". Compare its SHA-256 fingerprint with the one TacticalRMM's server has, and pin it if they are the same.",
			Fields:  map[string]string{"certificateSha256": fp}}
	}
	var pm errPinMismatch
	if errors.As(err, &pm) {
		return &apperr.Error{Kind: apperr.KindConflict, Code: CodeCertificate,
			Message: "The certificate TacticalRMM showed at " + host + " is not the one pinned.",
			Fields:  map[string]string{"certificateSha256": pm.got}}
	}
	if errors.Is(err, errBadCall) {
		return errBadCall
	}
	var why string
	switch {
	case errors.Is(err, addrpolicy.ErrRefused):
		s := err.Error()
		if i := strings.Index(s, addrpolicy.ErrRefused.Error()+": "); i >= 0 {
			s = s[i+len(addrpolicy.ErrRefused.Error())+2:]
		}
		return apperr.Invalid("address", s+".")
	case errors.Is(err, context.DeadlineExceeded):
		why = "it did not answer in time"
	case errors.Is(err, context.Canceled):
		return err
	default:
		why = unwrapURL(err).Error()
	}
	return apperr.Unavailable(CodeUnreachable, fmt.Sprintf("EasyRMM could not reach TacticalRMM at %s for %s: %s.", host, cl.name, strings.TrimSuffix(why, ".")))
}

// unwrapURL is the error inside a *url.Error, whose message holds the URL.
func unwrapURL(err error) error {
	var ue *url.Error
	if errors.As(err, &ue) && ue.Err != nil {
		return ue.Err
	}
	return err
}

// DashInfo reads GET /core/dashinfo/: the key works, and TRMM's version.
func (c *Client) DashInfo(ctx context.Context) (*DashInfo, error) {
	var out DashInfo
	if err := c.do(ctx, callDashInfo(), nil, &out, maxSmall, ReadTimeout); err != nil {
		return nil, err
	}
	return &out, nil
}

// Clients reads GET /clients/: the clients the key sees, each with its sites.
func (c *Client) Clients(ctx context.Context) ([]TRMMClient, error) {
	var out listOf[TRMMClient]
	if err := c.do(ctx, callClients(), nil, &out, maxList, ReadTimeout); err != nil {
		return nil, err
	}
	return out.items, nil
}

// Sites reads GET /clients/sites/: the sites the key sees.
func (c *Client) Sites(ctx context.Context) ([]TRMMSite, error) {
	var out listOf[TRMMSite]
	if err := c.do(ctx, callSites(), nil, &out, maxList, ReadTimeout); err != nil {
		return nil, err
	}
	return out.items, nil
}

// SiteAgents reads GET /agents/?site=<id>&detail=true: one site's computers.
func (c *Client) SiteAgents(ctx context.Context, site int64) ([]TRMMAgent, error) {
	cl, err := callSiteAgents(site)
	if err != nil {
		return nil, err
	}
	var out listOf[TRMMAgent]
	if err := c.do(ctx, cl, nil, &out, maxList, ReadTimeout); err != nil {
		return nil, err
	}
	return out.items, nil
}

// Agent reads GET /agents/<agent_id>/: one computer's detail.
func (c *Client) Agent(ctx context.Context, agentID string) (*TRMMAgentDetail, error) {
	cl, err := callAgent(agentID)
	if err != nil {
		return nil, err
	}
	var out TRMMAgentDetail
	if err := c.do(ctx, cl, nil, &out, maxDetail, ReadTimeout); err != nil {
		return nil, err
	}
	return &out, nil
}

// scriptRequest is the body of POST /scripts/<agent_id>/test/ (TRMM's
// scripts/views.py TestScript): the code is sent with the call, run as
// SYSTEM or root (run_as_user false), with no arguments and no environment.
type scriptRequest struct {
	Code      string   `json:"code"`
	Shell     string   `json:"shell"`
	Args      []string `json:"args"`
	EnvVars   []string `json:"env_vars"`
	Timeout   int      `json:"timeout"`
	RunAsUser bool     `json:"run_as_user"`
}

// RunScript runs one installer body on one computer through TRMM, and waits
// for the answer.
func (c *Client) RunScript(ctx context.Context, agentID, shell, code string) (*ScriptAnswer, error) {
	cl, err := callRunScript(agentID)
	if err != nil {
		return nil, err
	}
	body := scriptRequest{Code: code, Shell: shell, Args: []string{}, EnvVars: []string{}, Timeout: ScriptTimeout}
	var out ScriptAnswer
	if err := c.do(ctx, cl, body, &out, maxScript, scriptWait); err != nil {
		return nil, err
	}
	return &out, nil
}

// MinimumVersion is the oldest TRMM EasyRMM imports from. The import was
// designed against 1.6.1.
const MinimumVersion = 1

// CheckVersion refuses a TRMM older than 1.0, naming the version found.
func CheckVersion(v string) error {
	v = strings.TrimSpace(v)
	if v == "" {
		return apperr.Conflict(CodeVersion, "TacticalRMM did not say which version it is. EasyRMM imports from TacticalRMM 1.0 or later.")
	}
	num := strings.TrimPrefix(strings.TrimPrefix(v, "v"), "V")
	major, _, _ := strings.Cut(num, ".")
	n, err := strconv.Atoi(major)
	if err != nil || n < MinimumVersion {
		shown := v
		if len(shown) > 40 {
			shown = shown[:40]
		}
		return apperr.Conflict(CodeVersion, fmt.Sprintf("This is TacticalRMM %s. EasyRMM imports from TacticalRMM 1.0 or later: upgrade it first.", shown))
	}
	return nil
}
