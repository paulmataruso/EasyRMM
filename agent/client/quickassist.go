package client

import (
	"context"
	"encoding/json"
	"strconv"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
	"github.com/paulmataruso/easyrmm/internal/qaticket"
)

// QAEnrollRequest, QAEnrollResult, QAState and QACleanup are the Quick
// Assist runner's messages (ADR-0080); they are the server's types on the
// wire, kept here as JSON so the agent does not import the server.
type QAEnrollRequest struct {
	Ticket    string  `json:"ticket"`
	PublicKey string  `json:"publicKey"`
	Code      string  `json:"code"`
	Consent   bool    `json:"consent"`
	Facts     QAFacts `json:"facts"`
}

// QAFacts are what the runner says about its computer.
type QAFacts struct {
	Hostname string `json:"hostname"`
	OS       string `json:"os"`
	Platform string `json:"platform"`
	Version  string `json:"version"`
	Arch     string `json:"arch"`
	Elevated bool   `json:"elevated"`
}

// QAEnrollResult is the server's answer to a runner.
type QAEnrollResult struct {
	JobKey           string `json:"jobKey"`
	DeviceID         string `json:"deviceId"`
	SessionID        string `json:"sessionId"`
	HeartbeatSeconds int    `json:"heartbeatSeconds"`
	Organization     string `json:"organization"`
}

// QAState is the session's state as the runner sees it.
type QAState struct {
	State     string   `json:"state"`
	EndReason string   `json:"endReason"`
	Install   string   `json:"install"`
	Offer     *QAOffer `json:"offer"`
	// EasyPatchToken and EasyPatchServer are what the EasyPatch agent of an
	// elevated session enrolls with; empty when none is offered.
	EasyPatchToken  string `json:"easypatchToken"`
	EasyPatchServer string `json:"easypatchServer"`
	// EndsInSeconds and EndsFor say when and why an active session will end
	// by itself ("max_length" or "idle"); the runner warns shortly before.
	EndsInSeconds int    `json:"endsInSeconds"`
	EndsFor       string `json:"endsFor"`
	// Engine is the remote-control engine the server chose for the session
	// ("meshagent" or "direct"); empty from an older server is MeshAgent.
	Engine string `json:"engine"`
	// AwaitingCode is the tech-issued-code mode (ADR-0145): a technician has
	// issued the six-digit code, so the runner shows its input box for the
	// caller to type it.
	AwaitingCode bool `json:"awaitingCode"`
}

// QAOffer names what the user is asked to keep.
type QAOffer struct {
	Organization string `json:"organization"`
	Site         string `json:"site"`
}

// QACheck is one check of a cleanup report.
type QACheck struct {
	Name   string `json:"name"`
	OK     bool   `json:"ok"`
	Detail string `json:"detail,omitempty"`
}

// QACleanup is the runner's report of what it removed.
type QACleanup struct {
	Result         string    `json:"result"`
	Checks         []QACheck `json:"checks"`
	ManifestSHA256 string    `json:"manifestSha256"`
}

// QAEnroll starts a session from a ticket. It is not signed: the ticket is
// the proof, and the answer names the identity to sign with.
func (c *Client) QAEnroll(ctx context.Context, req QAEnrollRequest) (*QAEnrollResult, error) {
	body, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	var out QAEnrollResult
	if err := c.call(ctx, "POST", qaticket.PathEnroll, body, false, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// QACode trades the link code from the link page for the ticket a download
// would have carried, for a runner that came without one. Not signed.
func (c *Client) QACode(ctx context.Context, code string) ([]byte, error) {
	body, err := json.Marshal(map[string]string{"code": code})
	if err != nil {
		return nil, err
	}
	var out struct {
		Ticket []byte `json:"ticket"`
	}
	if err := c.call(ctx, "POST", qaticket.PathCode, body, false, &out); err != nil {
		return nil, err
	}
	return out.Ticket, nil
}

// QAStatus asks where the session stands; it also tells the server the
// runner is alive. With a wait, a server holds the answer for that long while
// the session still waits for the technician, and answers at once when it
// changes; an older server answers at once.
func (c *Client) QAStatus(ctx context.Context, wait time.Duration) (*QAState, error) {
	body := []byte("{}")
	if s := int(wait / time.Second); s > 0 {
		body = []byte(`{"waitSeconds":` + strconv.Itoa(s) + `}`)
	}
	var out QAState
	if err := c.call(ctx, "POST", qaticket.PathStatus, body, true, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// QAConfig is the small session configuration the runner reads before consent
// (ADR-0145): the window theme and accent, the overlay bar's template, and
// whether the technician issues the six-digit code (the caller types it). It
// is unsigned, like the public landing page; a failed fetch leaves the safe
// defaults (dark theme, default banner, the caller showing the code).
type QAConfig struct {
	Theme        string `json:"theme"`
	Accent       string `json:"accent"`
	Banner       string `json:"banner"`
	CodeFromTech bool   `json:"codeFromTech"`
}

// QAConfig fetches the session configuration, before consent and unsigned.
func (c *Client) QAConfig(ctx context.Context) (*QAConfig, error) {
	var out QAConfig
	if err := c.call(ctx, "POST", qaticket.PathConfig, []byte("{}"), false, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// QASubmitCode sends the code the caller typed, in the tech-issued-code mode
// (ADR-0145). It is signed by the session's key. The server answers 204 on a
// match and a 4xx on a wrong code, which do maps to an error.
func (c *Client) QASubmitCode(ctx context.Context, code string) error {
	body, err := json.Marshal(map[string]string{"code": code})
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, "POST", qaticket.PathSubmitCode, body, true)
	if err != nil {
		return err
	}
	return resp.Body.Close()
}

// QABranding is the server-wide splash branding (ADR-0080): a title, a message
// and a logo (PNG, base64), each possibly empty, which then means the default.
type QABranding struct {
	Title      string `json:"title"`
	Message    string `json:"message"`
	Logo       string `json:"logo"`
	LogoSHA256 string `json:"logoSha256"`
}

// QABranding fetches the branding for the splash. It is asked after the
// user's consent, over the session's signed connection.
func (c *Client) QABranding(ctx context.Context) (*QABranding, error) {
	var out QABranding
	if err := c.call(ctx, "POST", qaticket.PathBranding, []byte("{}"), true, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// QAMeshSteps are the runner's own times for the steps of a start, sent with
// the node id so a slow start can be seen. The Ago fields are milliseconds
// before this report; the others are milliseconds after the runner heard of
// the accept.
type QAMeshSteps struct {
	AllowAgoMs           int64 `json:"allowAgoMs"`
	DownloadStartedAgoMs int64 `json:"downloadStartedAgoMs"`
	DownloadDoneAgoMs    int64 `json:"downloadDoneAgoMs"`
	MeshStartedMs        int64 `json:"meshStartedMs"`
	NodeIDFoundMs        int64 `json:"nodeIdFoundMs"`
}

// QAMesh tells the server which MeshAgent node this session started, and how
// long each step of starting it took.
func (c *Client) QAMesh(ctx context.Context, nodeID string, steps QAMeshSteps) error {
	body, err := json.Marshal(struct {
		NodeID string `json:"nodeId"`
		QAMeshSteps
	}{nodeID, steps})
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, "POST", qaticket.PathMesh, body, true)
	if err != nil {
		return err
	}
	return resp.Body.Close()
}

// QAEngineSteps are the Direct engine's times, in milliseconds after the
// runner heard of the accept (ADR-0095).
type QAEngineSteps struct {
	DirectStartedMs    int64 `json:"directStartedMs"`
	DirectFirstFrameMs int64 `json:"directFirstFrameMs"`
}

// QAEngine tells the server how long the Direct engine took to start and to
// send its first picture.
func (c *Client) QAEngine(ctx context.Context, steps QAEngineSteps) error {
	body, err := json.Marshal(steps)
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, "POST", qaticket.PathEngine, body, true)
	if err != nil {
		return err
	}
	return resp.Body.Close()
}

// QAFallback tells the server the chosen engine cannot start on this computer
// and MeshAgent is used instead, with the reason the technician reads.
func (c *Client) QAFallback(ctx context.Context, reason string) error {
	body, err := json.Marshal(map[string]string{"reason": reason})
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, "POST", qaticket.PathFallback, body, true)
	if err != nil {
		return err
	}
	return resp.Body.Close()
}

// QADirect opens the runner's end of the Direct engine's stream (ADR-0095).
func (c *Client) QADirect(ctx context.Context) (*websocket.Conn, error) {
	ws, _, err := c.dialSigned(ctx, qadirect.PathRunner, qadirect.Subprotocol)
	if err != nil {
		return nil, err
	}
	ws.SetReadLimit(qadirect.MaxClip + 64) // the largest message the technician sends is a clipboard text; a file chunk is smaller
	return ws, nil
}

// QAInstall tells the server the user's answer to "keep the agent". On yes
// the answer carries the token for the one enrollment that installs it.
func (c *Client) QAInstall(ctx context.Context, accept bool) (string, error) {
	body, err := json.Marshal(map[string]bool{"accept": accept})
	if err != nil {
		return "", err
	}
	var out struct {
		Token string `json:"token"`
	}
	if err := c.call(ctx, "POST", qaticket.PathInstall, body, true, &out); err != nil {
		return "", err
	}
	return out.Token, nil
}

// QAConverted reports that the permanent agent is in place.
func (c *Client) QAConverted(ctx context.Context) error {
	resp, err := c.do(ctx, "POST", qaticket.PathConverted, []byte("{}"), true)
	if err != nil {
		return err
	}
	return resp.Body.Close()
}

// QAEnd reports the end of the session and its cleanup.
func (c *Client) QAEnd(ctx context.Context, reason string, rep *QACleanup) error {
	body, err := json.Marshal(map[string]any{"reason": reason, "cleanup": rep})
	if err != nil {
		return err
	}
	resp, err := c.do(ctx, "POST", qaticket.PathEnd, body, true)
	if err != nil {
		return err
	}
	return resp.Body.Close()
}
