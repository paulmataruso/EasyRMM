// Package client talks to an EasyRMM server for the agent: enrollment,
// signed heartbeats and the MeshAgent downloads (ADR-0015).
package client

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/wallpaperdesign"
)

// Client is a connection to one EasyRMM server.
type Client struct {
	base *url.URL
	// http and ws are replaced as one by Retrust when a trust instruction
	// widens the agent's trust (ADR-0055).
	http atomic.Pointer[http.Client]
	// ws is the HTTP client of the channel's connection: the same transport
	// and roots, HTTP/1.1 only, and no overall timeout (ADR-0059).
	ws     atomic.Pointer[http.Client]
	custom bool // Options.Transport was given: Retrust changes nothing
	// noRedirect: Options.NoRedirect.
	noRedirect bool
	device     string
	key        ed25519.PrivateKey
	now        func() time.Time
	agent      string
	// level is the protocol level of the last heartbeat answer, 1 for an
	// answer without one; known is closed at the first answer. Request
	// fields added after level 2 are sent only while level is 2 or higher
	// (ADR-0009). Nothing waits for the first answer after knownBy.
	level     atomic.Int32
	known     chan struct{}
	knownOnce sync.Once
	knownBy   time.Time
}

// LevelWait bounds how long after a client is made a result waits for the
// first heartbeat answer: a result is reported in the job loop, which must
// not stall when heartbeats fail. Past it a result is sent as to a server
// of level 1 (ADR-0064).
const LevelWait = 30 * time.Second

// Options configure a Client.
type Options struct {
	// Server is the server's public URL, https://rmm.example.com.
	Server string
	// CAFile, if set, is a PEM bundle trusted instead of the system roots,
	// for servers with a private certificate authority.
	CAFile string
	// TrustSystem makes CAFile an addition to the system roots instead of
	// their replacement: the agent's trust after a trust instruction
	// (ADR-0055). Without a CAFile it changes nothing.
	TrustSystem bool
	// Version is the agent version, sent as the User-Agent.
	Version string
	// Transport replaces the HTTP transport (tests).
	Transport http.RoundTripper
	// NoRedirect makes the client follow no redirect: an answer that is not 2xx,
	// a redirect included, is an error. The check of an address is made so
	// (ADR-0061).
	NoRedirect bool
}

// New returns a client that is not yet enrolled.
func New(o Options) (*Client, error) {
	u, err := ParseServer(o.Server)
	if err != nil {
		return nil, err
	}
	rt := o.Transport
	if rt == nil {
		t, err := transport(o.CAFile, o.TrustSystem, u.Hostname())
		if err != nil {
			return nil, err
		}
		rt = t
	}
	c := &Client{
		base:       u,
		custom:     o.Transport != nil,
		noRedirect: o.NoRedirect,
		now:        time.Now,
		agent:      "easyrmm-agent/" + o.Version,
		known:      make(chan struct{}),
		knownBy:    time.Now().Add(LevelWait),
	}
	c.setTransport(rt)
	return c, nil
}

// transport builds the HTTP transport that trusts the system's roots, or, with
// a CA file, that file alone, or, with trustSystem too, both (ADR-0055). The
// plain cases use Go's own verification; only the two together need ours.
// A DNS name is always reached through both (ADR-0055, 5b1): the file is the
// internal authority of an IP address, and a name may carry a public
// certificate, as when a deployment moves from an address to a name.
func transport(caFile string, trustSystem bool, host string) (*http.Transport, error) {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12}
	if caFile == "" {
		return t, nil
	}
	pem, err := os.ReadFile(caFile) //nolint:gosec // a path the administrator chose
	if err != nil {
		return nil, fmt.Errorf("reading the CA file: %w", err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pem) {
		return nil, fmt.Errorf("%s holds no PEM certificates", caFile)
	}
	if _, err := netip.ParseAddr(strings.Trim(host, "[]")); err != nil {
		trustSystem = true // a DNS name
	}
	if !trustSystem {
		t.TLSClientConfig.RootCAs = pool
		return t, nil
	}
	// Go verifies against one set of roots. Here the chain is checked on its
	// own, against the system's roots first (the platform's verifier on
	// Windows) and then against the CA file, with the server name the
	// connection was made for; nothing else is relaxed.
	t.TLSClientConfig.InsecureSkipVerify = true //nolint:gosec // VerifyConnection below verifies in full
	t.TLSClientConfig.VerifyConnection = verifyEither(pool, host)
	return t, nil
}

// verifyEither verifies the server's chain for host, the server the client was
// made for, against the system's roots or, failing that, pool. The host is not
// read from the connection: it carries no server name for an IP address.
func verifyEither(pool *x509.CertPool, host string) func(tls.ConnectionState) error {
	return func(cs tls.ConnectionState) error {
		if len(cs.PeerCertificates) == 0 || host == "" {
			return errors.New("the server sent no certificate, or the client has no server name")
		}
		inter := x509.NewCertPool()
		for _, c := range cs.PeerCertificates[1:] {
			inter.AddCert(c)
		}
		opts := x509.VerifyOptions{DNSName: host, Intermediates: inter, KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
		if _, err := cs.PeerCertificates[0].Verify(opts); err == nil {
			return nil
		}
		opts.Roots = pool
		_, err := cs.PeerCertificates[0].Verify(opts)
		return err
	}
}

func (c *Client) setTransport(rt http.RoundTripper) {
	wsRT := rt
	if t, ok := rt.(*http.Transport); ok {
		t = t.Clone()
		t.ForceAttemptHTTP2 = false
		t.TLSNextProto = map[string]func(string, *tls.Conn) http.RoundTripper{}
		wsRT = t
	}
	hc := &http.Client{Transport: rt, Timeout: 5 * time.Minute}
	if c.noRedirect {
		hc.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	}
	c.http.Store(hc)
	c.ws.Store(&http.Client{Transport: wsRT})
}

// Retrust makes the client trust what a trust instruction widened it to
// (ADR-0055): the system's roots and caFile together. Connections already
// open go on; new ones verify as now configured. A client made with a
// transport of its own keeps it.
func (c *Client) Retrust(caFile string, trustSystem bool) error {
	if c.custom {
		return nil
	}
	t, err := transport(caFile, trustSystem, c.base.Hostname())
	if err != nil {
		return err
	}
	c.setTransport(t)
	return nil
}

// Level is the protocol level of the server's last heartbeat answer
// (ADR-0009): 1 for an answer without a level, 0 before the first answer
// in this process.
func (c *Client) Level() int { return int(c.level.Load()) }

// newFields reports whether request fields added after protocol level 2
// may be sent: the last heartbeat answer was of level 2 or higher.
func (c *Client) newFields() bool { return c.level.Load() >= 2 }

// ParseServer checks a server URL: https (or http for loopback testing),
// with a host and no path, query or credentials.
func ParseServer(s string) (*url.URL, error) {
	u, err := url.Parse(strings.TrimSuffix(strings.TrimSpace(s), "/"))
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return nil, fmt.Errorf("%q is not a server address; use https://rmm.example.com", s)
	}
	switch u.Scheme {
	case "https":
	case "http":
		if h := u.Hostname(); h != "localhost" && h != "127.0.0.1" && h != "::1" {
			return nil, fmt.Errorf("%q must use https", s)
		}
	default:
		return nil, fmt.Errorf("%q must use https", s)
	}
	u.Path = ""
	return u, nil
}

// Server returns the server URL.
func (c *Client) Server() string { return c.base.String() }

// SetIdentity makes the client sign requests as an enrolled device.
func (c *Client) SetIdentity(device string, key ed25519.PrivateKey) {
	c.device, c.key = device, key
}

// Error is an error response from the server.
type Error struct {
	Status  int
	Code    string
	Message string
	// RetryAfter is the answer's Retry-After header, 0 for none.
	RetryAfter time.Duration
}

func (e *Error) Error() string {
	if e.Message != "" {
		return fmt.Sprintf("server answered %d %s: %s", e.Status, e.Code, e.Message)
	}
	return fmt.Sprintf("server answered %d", e.Status)
}

// Said is the server's sentence where it wrote one for the person at the
// computer (a refusal of Get help, ADR-0121), else "".
func (e *Error) Said() string {
	if strings.HasPrefix(e.Code, "help_") {
		return e.Message
	}
	return ""
}

// Code returns the server's error code for err, or "".
func Code(err error) string {
	var e *Error
	if errors.As(err, &e) {
		return e.Code
	}
	return ""
}

// Enroll exchanges a deployment token for a device identity.
func (c *Client) Enroll(ctx context.Context, token string, pub ed25519.PublicKey, f agentproto.Facts) (*agentproto.EnrollResponse, error) {
	body, err := json.Marshal(agentproto.EnrollRequest{
		Token: token, PublicKey: base64.StdEncoding.EncodeToString(pub), Facts: f,
	})
	if err != nil {
		return nil, err
	}
	var out agentproto.EnrollResponse
	return &out, c.call(ctx, http.MethodPost, agentproto.PathEnroll, body, false, &out)
}

// Heartbeat reports the device's facts and metrics.
func (c *Client) Heartbeat(ctx context.Context, req agentproto.HeartbeatRequest) (*agentproto.HeartbeatResponse, error) {
	body, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	var out agentproto.HeartbeatResponse
	resp, nonce, err := c.send(ctx, http.MethodPost, agentproto.PathHeartbeat, body, true)
	if err != nil {
		return &out, err
	}
	defer func() { _ = resp.Body.Close() }()
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&out); err != nil {
		return &out, fmt.Errorf("reading the server's answer: %w", err)
	}
	// The nonce a move instruction in this answer is bound to (ADR-0061).
	out.Nonce = nonce
	c.level.Store(int32(max(min(out.Protocol, 1<<20), 1))) //nolint:gosec // bounded above
	c.knownOnce.Do(func() { close(c.known) })
	return &out, nil
}

// Inventory uploads the device's inventory, body being its JSON exactly
// as hashed (ADR-0018). It returns the hash the server stored. The caller
// leaves out the fields added after protocol level 2 while Level is below
// 2, as the hash covers exactly what is sent.
func (c *Client) Inventory(ctx context.Context, body []byte) (string, error) {
	var out agentproto.InventoryResponse
	if err := c.call(ctx, http.MethodPost, agentproto.PathInventory, body, true, &out); err != nil {
		return "", err
	}
	return out.Hash, nil
}

// Signed is the server's signature on a download the agent runs
// (agentproto.SignDownload) and what it covers. Nothing downloaded is used
// before Verify succeeds.
type Signed struct {
	Device, Target, Nonce, Signature string
	SHA256                           [sha256.Size]byte
}

// Verify checks the signature with the server keys the agent trusts.
func (s Signed) Verify(keys agentproto.Keys) error {
	return agentproto.VerifyDownload(keys, s.Signature, s.Device, s.Target, s.Nonce, s.SHA256)
}

// MeshAgent downloads the MeshAgent binary for a platform into w and
// returns the server's signature on it, for the caller to verify before it
// uses what w holds.
func (c *Client) MeshAgent(ctx context.Context, goos, goarch string, w io.Writer) (Signed, error) {
	q := url.Values{"os": {goos}, "arch": {goarch}}
	target := agentproto.PathMeshAgent + "?" + q.Encode()
	resp, nonce, err := c.send(ctx, http.MethodGet, target, nil, true)
	if err != nil {
		return Signed{}, err
	}
	defer func() { _ = resp.Body.Close() }()
	// A body shorter than its Content-Length fails as io.ErrUnexpectedEOF.
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(w, h), io.LimitReader(resp.Body, agentproto.MaxMeshAgentBytes+1))
	switch {
	case err != nil:
		return Signed{}, fmt.Errorf("downloading MeshAgent: %w", err)
	case n > agentproto.MaxMeshAgentBytes:
		return Signed{}, fmt.Errorf("downloading MeshAgent: larger than %d bytes", agentproto.MaxMeshAgentBytes)
	}
	return c.signed(resp, target, nonce, [sha256.Size]byte(h.Sum(nil))), nil
}

func (c *Client) signed(resp *http.Response, target, nonce string, sum [sha256.Size]byte) Signed {
	return Signed{Device: c.device, Target: target, Nonce: nonce, Signature: resp.Header.Get(agentproto.HeaderDownloadSignature), SHA256: sum}
}

// Download downloads one of the server's agent builds into w (ADR-0027).
// The caller checks what it got against the update it acts on. The request is
// signed, so a server that holds back test builds from some organizations
// (its dev scope) knows whose build to hand out.
func (c *Client) Download(ctx context.Context, file string, w io.Writer) error {
	resp, err := c.do(ctx, http.MethodGet, agentproto.PathAgentDownload(url.PathEscape(file)), nil, true)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	// A body shorter than its Content-Length fails as io.ErrUnexpectedEOF.
	_, err = io.Copy(w, resp.Body)
	return err
}

// Package downloads a private software package by its catalog id, from the
// byte offset, into w (ADR-0092). The request is signed, so the server serves
// it only to a device with a run installing it. The caller checks the hash the
// job signed.
func (c *Client) Package(ctx context.Context, id string, offset int64, w io.Writer) error {
	resp, err := c.do(ctx, http.MethodGet, agentproto.PathSoftwarePackage(url.PathEscape(id), offset), nil, true)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	// A body shorter than its Content-Length fails as io.ErrUnexpectedEOF.
	_, err = io.Copy(w, resp.Body)
	return err
}

// OfficePayloadFile downloads one file of an Office payload the server keeps,
// from the byte offset, into w. The request is signed. The caller checks the
// size and SHA-256 the job's signed argument names.
func (c *Client) OfficePayloadFile(ctx context.Context, id, name string, offset int64, w io.Writer) error {
	resp, err := c.do(ctx, http.MethodGet, agentproto.PathOfficePayload(url.PathEscape(id), name, offset), nil, true)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	// A body shorter than its Content-Length fails as io.ErrUnexpectedEOF.
	_, err = io.Copy(w, resp.Body)
	return err
}

// MeshSettings returns the MeshAgent settings for the device's site and
// the server's signature on them, for the caller to verify before using
// them.
func (c *Client) MeshSettings(ctx context.Context) ([]byte, Signed, error) {
	resp, nonce, err := c.send(ctx, http.MethodGet, agentproto.PathMeshSettings, nil, true)
	if err != nil {
		return nil, Signed{}, err
	}
	defer func() { _ = resp.Body.Close() }()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if err != nil {
		return nil, Signed{}, err
	}
	return b, c.signed(resp, agentproto.PathMeshSettings, nonce, sha256.Sum256(b)), nil
}

// do sends a request and returns a 2xx response; other statuses become an
// *Error.
func (c *Client) do(ctx context.Context, method, target string, body []byte, sign bool) (*http.Response, error) {
	resp, _, err := c.send(ctx, method, target, body, sign)
	return resp, err
}

// send is do that also returns the nonce a signed request carried, which
// the server's signature on its answer covers.
func (c *Client) send(ctx context.Context, method, target string, body []byte, sign bool) (*http.Response, string, error) {
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.base.String()+target, rd)
	if err != nil {
		return nil, "", err
	}
	req.Header.Set("User-Agent", c.agent)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	var nonce string
	if sign {
		if c.key == nil {
			return nil, "", errors.New("the agent is not enrolled")
		}
		h, err := agentproto.Sign(c.key, c.device, method, target, body, c.now())
		if err != nil {
			return nil, "", err
		}
		req.Header.Set("Authorization", h)
		a, _ := agentproto.Parse(h) // what Sign wrote parses
		nonce = a.Nonce
	}
	resp, err := c.http.Load().Do(req)
	if err != nil {
		return nil, "", err
	}
	if resp.StatusCode/100 == 2 {
		return resp, nonce, nil
	}
	defer func() { _ = resp.Body.Close() }()
	e := &Error{Status: resp.StatusCode}
	var env struct {
		Error struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if b, err := io.ReadAll(io.LimitReader(resp.Body, 64<<10)); err == nil && json.Unmarshal(b, &env) == nil {
		e.Code, e.Message = env.Error.Code, env.Error.Message
	}
	return nil, "", e
}

// Poll waits for jobs (ADR-0017). The server holds the request for up to
// agentproto.PollWait. accepts, the job capabilities this build takes
// (ADR-0064), is sent only while the last heartbeat answer was of protocol
// level 2 or higher: a process's first poll, before any answer, says
// nothing, and the server keeps what it was told before.
func (c *Client) Poll(ctx context.Context, accepts []string, keys []agentproto.TrustedKey) (*agentproto.PollResponse, error) {
	var req agentproto.PollRequest
	if c.newFields() {
		req.Accepts = append([]string{}, accepts...)
		// Like Accepts, only while the last answer was of level 2 or higher
		// (ADR-0009): the server keys the agent trusts (ADR-0057).
		req.JobKeys = keys
	}
	body, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	var out agentproto.PollResponse
	// Eight jobs with 64 KiB scripts and their arguments, base64-encoded.
	return &out, c.callLimit(ctx, http.MethodPost, agentproto.PathJobsPoll, body, true, &out, 8<<20)
}

// Start asks whether a delivered run may start now.
func (c *Client) Start(ctx context.Context, runID string) (*agentproto.StartResponse, error) {
	var out agentproto.StartResponse
	return &out, c.call(ctx, http.MethodPost, agentproto.PathJobStart(runID), []byte("{}"), true, &out)
}

// LiveOutput posts the tail of a running script's output. It is not
// retried: the next post carries newer output.
func (c *Client) LiveOutput(ctx context.Context, runID string, r agentproto.LiveOutputRequest) error {
	body, err := json.Marshal(r)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathJobLiveOutput(runID), body, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}

// UploadFileChunk posts one chunk of a file a run hands back (ADR-0068, slice
// 5): chunk number index of total, of a file called name whose whole is size
// bytes with the given SHA-256.
func (c *Client) UploadFileChunk(ctx context.Context, runID, name string, index, total int, size int64, sha string, chunk []byte) error {
	q := url.Values{}
	q.Set("name", name)
	q.Set("index", strconv.Itoa(index))
	q.Set("total", strconv.Itoa(total))
	q.Set("size", strconv.FormatInt(size, 10))
	q.Set("sha256", sha)
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathJobFile(runID)+"?"+q.Encode(), chunk, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}

// DownloadInputChunk fetches chunk index of a large input of a run (WP-M2),
// for the run's own device while the run is open. The caller checks the whole
// against the size and SHA-256 the signed job names.
func (c *Client) DownloadInputChunk(ctx context.Context, runID, name string, index int) ([]byte, error) {
	target := "/api/agent/v1/jobs/" + url.PathEscape(runID) + "/inputs/" + url.PathEscape(name) + "?index=" + strconv.Itoa(index)
	resp, err := c.do(ctx, http.MethodGet, target, nil, true)
	if err != nil {
		return nil, err
	}
	defer func() { _ = resp.Body.Close() }()
	b, err := io.ReadAll(io.LimitReader(resp.Body, agentproto.FileChunk+1))
	if err != nil {
		return nil, err
	}
	if len(b) > agentproto.FileChunk {
		return nil, errors.New("the server's chunk is larger than a chunk can be")
	}
	return b, nil
}

// Result reports how a run ended. The program it started, a structured
// job's result and the build that ran it go only to a server of protocol
// level 2 or higher; a result that names one waits for
// this process's first heartbeat answer to know the level, so a result kept
// across a restart still carries it (ADR-0064), until LevelWait after the
// client was made: then it goes without, as to a server of level 1.
func (c *Client) Result(ctx context.Context, runID string, r agentproto.ResultRequest) error {
	if r.Interpreter != nil || r.Result != "" || r.AgentVersion != "" {
		if wait := time.Until(c.knownBy); wait > 0 {
			t := time.NewTimer(wait)
			select {
			case <-c.known:
			case <-t.C:
			case <-ctx.Done():
				t.Stop()
				return ctx.Err()
			}
			t.Stop()
		}
		if !c.newFields() {
			// A server of level 1 reads none of the newer fields; a structured
			// job only comes from one that does (ADR-0067).
			r.Interpreter, r.Result, r.ResultCut, r.AgentVersion = nil, "", false, ""
		}
	}
	body, err := json.Marshal(r)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathJobResult(runID), body, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}

// Hardware sends a hardware report, already encoded (ADR-0065). A server
// without the endpoint answers 404, an *Error the caller may drop.
func (c *Client) Hardware(ctx context.Context, body []byte) error {
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathHardware, body, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}

// BMCTargets asks for the controllers this computer reads as its site's BMC
// reader (ADR-0098), with their accounts; an empty list when it is not the
// reader. A server without the endpoint answers 404, an *Error the caller may
// drop.
func (c *Client) BMCTargets(ctx context.Context) (agentproto.BMCTargets, error) {
	var out agentproto.BMCTargets
	err := c.callLimit(ctx, http.MethodPost, agentproto.PathBMCTargets, []byte("{}"), true, &out, 1<<20)
	return out, err
}

// BMCReadings sends the readings of the controllers (ADR-0098).
func (c *Client) BMCReadings(ctx context.Context, r agentproto.BMCReadings) error {
	body, err := json.Marshal(r)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathBMCReadings, body, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}

// AgentLogs sends a batch of log records (ADR-0069) and returns the
// server's answer. A server without the endpoint answers 404, which the
// caller finds with errors.As and an *Error.
func (c *Client) AgentLogs(ctx context.Context, b agentproto.LogBatch) (agentproto.LogAck, error) {
	body, err := json.Marshal(b)
	if err != nil {
		return agentproto.LogAck{}, err
	}
	var out agentproto.LogAck
	err = c.call(ctx, http.MethodPost, agentproto.PathAgentLogs, body, true, &out)
	return out, err
}

// CollectedLogs sends a batch of the log collector's blocks (ADR-0060) and
// returns the server's answer. A server without the endpoint answers 404,
// and one whose log store is down 503, each an *Error the caller may keep the
// blocks for.
func (c *Client) CollectedLogs(ctx context.Context, b agentproto.CollectedBatch) (agentproto.CollectedAck, error) {
	body, err := json.Marshal(b)
	if err != nil {
		return agentproto.CollectedAck{}, err
	}
	var out agentproto.CollectedAck
	err = c.call(ctx, http.MethodPost, agentproto.PathCollectedLogs, body, true, &out)
	return out, err
}

// EscrowVolumes reports the BitLocker volumes and their recovery-password
// protectors' IDs and learns which need escrow (ADR-0081). Never a password.
func (c *Client) EscrowVolumes(ctx context.Context, rep agentproto.EscrowVolumesReport) (agentproto.EscrowVolumesAnswer, error) {
	body, err := json.Marshal(rep)
	if err != nil {
		return agentproto.EscrowVolumesAnswer{}, err
	}
	var out agentproto.EscrowVolumesAnswer
	err = c.call(ctx, http.MethodPost, agentproto.PathEscrowVolumes, body, true, &out)
	return out, err
}

// EscrowUpload sends one sealed recovery key (ADR-0081).
func (c *Client) EscrowUpload(ctx context.Context, rec agentproto.EscrowRecord) (agentproto.EscrowAnswer, error) {
	body, err := json.Marshal(rec)
	if err != nil {
		return agentproto.EscrowAnswer{}, err
	}
	var out agentproto.EscrowAnswer
	err = c.call(ctx, http.MethodPost, agentproto.PathEscrow, body, true, &out)
	return out, err
}

// Removed reports how uninstalling the agent on the server's instruction
// went (ADR-0050).
func (c *Client) Removed(ctx context.Context, r agentproto.RemovedReport) error {
	body, err := json.Marshal(r)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathRemoved, body, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}

// Tamper reports an attempt on the agent's own protection (ADR-0116).
func (c *Client) Tamper(ctx context.Context, r agentproto.TamperReport) error {
	body, err := json.Marshal(r)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathTamper, body, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}

// call sends a request and decodes its JSON answer into dst.
func (c *Client) call(ctx context.Context, method, target string, body []byte, sign bool, dst any) error {
	return c.callLimit(ctx, method, target, body, sign, dst, 1<<20)
}

// callLimit is call with a limit on the answer's size.
func (c *Client) callLimit(ctx context.Context, method, target string, body []byte, sign bool, dst any, limit int64) error {
	resp, err := c.do(ctx, method, target, body, sign)
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	if err := json.NewDecoder(io.LimitReader(resp.Body, limit)).Decode(dst); err != nil {
		return fmt.Errorf("reading the server's answer: %w", err)
	}
	return nil
}

// UninstalledWait is how long the agent gives the server to hear that it is
// being uninstalled: best effort, never a reason to fail a removal.
const UninstalledWait = 10 * time.Second

// Uninstalled tells the server that this agent is being uninstalled without
// the server's instruction (ADR-0053, ADR-0056). A server that does not have
// the endpoint answers 404 (ADR-0009); the caller takes any error as "the
// server did not hear" and goes on.
func (c *Client) Uninstalled(ctx context.Context, r agentproto.UninstalledReport) error {
	ctx, cancel := context.WithTimeout(ctx, UninstalledWait)
	defer cancel()
	body, err := json.Marshal(r)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, http.MethodPost, agentproto.PathUninstalled, body, true)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Body.Close()
}

// WallpaperDesign reads the document of the organization's wallpaper design
// (ADR-0142).
func (c *Client) WallpaperDesign(ctx context.Context, id string) ([]byte, error) {
	return c.bytes(ctx, agentproto.PathWallpaperDesign(url.PathEscape(id)), wallpaperdesign.MaxDocument)
}

// WallpaperAsset reads one picture of that design.
func (c *Client) WallpaperAsset(ctx context.Context, sha string) ([]byte, error) {
	return c.bytes(ctx, agentproto.PathWallpaperAsset(url.PathEscape(sha)), wallpaperdesign.MaxAssetBytes)
}

// bytes reads a signed GET whole, refusing more than limit bytes.
func (c *Client) bytes(ctx context.Context, target string, limit int64) ([]byte, error) {
	resp, err := c.do(ctx, http.MethodGet, target, nil, true)
	if err != nil {
		return nil, err
	}
	defer func() { _ = resp.Body.Close() }()
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(b)) > limit {
		return nil, errors.New("the server's answer is too large")
	}
	return b, nil
}
