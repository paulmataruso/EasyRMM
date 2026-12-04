package redfish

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
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Limits (ADR-0098, decision 6).
const (
	requestWait = 20 * time.Second
	maxBody     = 2 << 20
	maxMembers  = 16
	maxLogPages = 3
	maxEntries  = agentproto.MaxRedfishEvents
)

// readable is the only form of path the client will GET: under /redfish/v1/,
// plain characters, and at most a $skiptoken query. Nothing else is asked, so a
// link in an answer cannot send the client somewhere it should not go.
var readable = regexp.MustCompile(`^/redfish/v1(?:/[A-Za-z0-9_.#:-]+)*/?(?:\?\$skiptoken=[0-9A-Za-z_-]{1,64})?$`)

// ErrPin is returned when the controller's certificate is not the pinned one.
var ErrPin = errors.New("the controller's certificate is not the one pinned")

// Client reads one controller. Pin is the certificate's SHA-256 as lower-case
// hex; empty trusts the first certificate seen (Fingerprint tells which).
type Client struct {
	// Base is https://host[:port]
	Base     string
	Username string
	Password string
	Pin      string

	mu          sync.Mutex
	fingerprint string
	token       string
	sessionURL  string
	basic       bool
	http        *http.Client
}

// Fingerprint is the SHA-256 of the certificate the controller presented.
func (c *Client) Fingerprint() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.fingerprint
}

func (c *Client) client() *http.Client {
	if c.http != nil {
		return c.http
	}
	c.http = &http.Client{Timeout: requestWait, Transport: &http.Transport{
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
			// A controller's certificate is usually self-signed: it is checked
			// against the pin instead of a chain (ADR-0098, decision 4).
			InsecureSkipVerify: true, //nolint:gosec // VerifyPeerCertificate pins the certificate
			VerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {
				if len(raw) == 0 {
					return errors.New("no certificate")
				}
				sum := sha256.Sum256(raw[0])
				fp := hex.EncodeToString(sum[:])
				c.mu.Lock()
				c.fingerprint = fp
				c.mu.Unlock()
				if c.Pin != "" && !strings.EqualFold(c.Pin, fp) {
					return ErrPin
				}
				return nil
			},
		},
		DisableKeepAlives: true,
	}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	return c.http
}

func (c *Client) do(ctx context.Context, method, path string, body []byte) (*http.Response, []byte, error) {
	u, err := url.Parse(c.Base)
	if err != nil || u.Scheme != "https" || u.Host == "" {
		return nil, nil, errors.New("the controller's address must be https://host")
	}
	req, err := http.NewRequestWithContext(ctx, method, strings.TrimRight(c.Base, "/")+path, bytes.NewReader(body))
	if err != nil {
		return nil, nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("OData-Version", "4.0")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	c.mu.Lock()
	token, basic := c.token, c.basic
	c.mu.Unlock()
	switch {
	case token != "":
		req.Header.Set("X-Auth-Token", token)
	case basic:
		req.SetBasicAuth(c.Username, c.Password)
	}
	resp, err := c.client().Do(req)
	if err != nil {
		return nil, nil, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, maxBody+1))
	if err != nil {
		return nil, nil, err
	}
	if len(b) > maxBody {
		return nil, nil, errors.New("the answer is larger than 2 MiB")
	}
	return resp, b, nil
}

// get reads one resource. Only paths of the readable form are asked.
func (c *Client) get(ctx context.Context, path string) ([]byte, error) {
	if !readable.MatchString(path) || strings.Contains(path, "..") {
		return nil, fmt.Errorf("refusing to read %q", path)
	}
	resp, b, err := c.do(ctx, http.MethodGet, path, nil)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%s: status %d", path, resp.StatusCode)
	}
	return b, nil
}

// open starts a session, or falls back to Basic where the controller has no
// session service (ADR-0098, decision 3).
func (c *Client) open(ctx context.Context) error {
	body, _ := json.Marshal(map[string]string{"UserName": c.Username, "Password": c.Password})
	resp, _, err := c.do(ctx, http.MethodPost, "/redfish/v1/SessionService/Sessions", body)
	if err != nil {
		return err
	}
	switch resp.StatusCode {
	case http.StatusCreated, http.StatusOK:
		tok := resp.Header.Get("X-Auth-Token")
		if tok == "" {
			return errors.New("the controller made a session and gave no token")
		}
		c.mu.Lock()
		c.token = tok
		if loc := resp.Header.Get("Location"); readableSession(loc) {
			c.sessionURL = loc
		}
		c.mu.Unlock()
		return nil
	case http.StatusUnauthorized, http.StatusForbidden:
		return errors.New("the controller refused the account")
	}
	c.mu.Lock()
	c.basic = true
	c.mu.Unlock()
	return nil
}

var sessionPath = regexp.MustCompile(`^/redfish/v1/SessionService/Sessions/[A-Za-z0-9_.-]+$`)

// readableSession returns whether a session's Location is a path of the
// session collection, as a path (a full URL is cut to its path).
func readableSession(loc string) bool {
	if u, err := url.Parse(loc); err == nil {
		loc = u.Path
	}
	return sessionPath.MatchString(loc)
}

// close deletes the session.
func (c *Client) close(ctx context.Context) {
	c.mu.Lock()
	loc := c.sessionURL
	c.mu.Unlock()
	if loc == "" {
		return
	}
	if u, err := url.Parse(loc); err == nil {
		loc = u.Path
	}
	_, _, _ = c.do(ctx, http.MethodDelete, loc, nil)
}
