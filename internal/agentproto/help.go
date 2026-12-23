package agentproto

import "time"

// Get help (ADR-0121): the person at a computer asks their IT team for help
// from the tray. The tray hands the request to the EasyRMM agent's service
// over a local pipe, and the service carries it here, signed with the device
// key like every agent request.

// The agent's routes for Get help.
const (
	PathHelpState    = "/api/agent/v1/help/state"
	PathHelpRequests = "/api/agent/v1/help/requests"
	PathHelpConnect  = "/api/agent/v1/help/connect"
)

// CapHelp is what an agent that carries Get help lists with its job polls
// (PollRequest.Accepts).
const CapHelp = "help.v1"

// The limits of a request. The server enforces them; the agent and the tray
// keep to them first.
const (
	MaxHelpText        = 2000
	MaxHelpShots       = 4
	MaxHelpShotBytes   = 1 << 20
	MaxHelpShotSide    = 2560
	MaxHelpUser        = 200
	MaxHelpSubmitBody  = 6 << 20
	MaxHelpStateAnswer = 2 << 20
)

// The states of a request.
const (
	HelpOpen       = "open"
	HelpInProgress = "in_progress"
	HelpClosed     = "closed"
)

// The answers to a connect question.
const (
	HelpAllow       = "allow"
	HelpRefuse      = "refuse"
	HelpUnavailable = "unavailable"
)

// HelpPolicy is what a heartbeat answer says of Get help, on Windows only.
// Revision changes whenever HelpState would: the settings, the branding, a
// request's state or a connect question. The agent reads the state again
// when it differs from the one it holds.
type HelpPolicy struct {
	Enabled  bool   `json:"enabled"`
	Revision string `json:"revision,omitempty"`
}

// HelpState is what the server tells the agent to show.
type HelpState struct {
	Enabled      bool   `json:"enabled"`
	Label        string `json:"label,omitempty"`
	Organization string `json:"organization,omitempty"`
	// Title and Logo (a base64 PNG) are the server's Quick Assist branding.
	Title          string              `json:"title,omitempty"`
	Logo           string              `json:"logo,omitempty"`
	ScreenshotDays int                 `json:"screenshotDays,omitempty"`
	Requests       []HelpRequestStatus `json:"requests,omitempty"`
	Connects       []HelpConnectAsk    `json:"connects,omitempty"`
}

// HelpRequestStatus is where one request stands. The agent shows it only to
// the Windows user who made it.
type HelpRequestStatus struct {
	ID             string    `json:"id"`
	Reference      string    `json:"reference"`
	User           string    `json:"user"`
	State          string    `json:"state"`
	Assignee       string    `json:"assignee,omitempty"`
	ClosingMessage string    `json:"closingMessage,omitempty"`
	CreatedAt      time.Time `json:"createdAt"`
}

// HelpConnectAsk is a technician asking to see and control the screen.
type HelpConnectAsk struct {
	ID         string    `json:"id"`
	RequestID  string    `json:"requestId"`
	User       string    `json:"user"`
	Session    int       `json:"session"`
	Technician string    `json:"technician"`
	ExpiresAt  time.Time `json:"expiresAt"`
}

// HelpSubmit is a new request. ID is chosen by the sender, so that a resend
// of the same request is taken once. User and Session are what Windows says
// of the tray's connection, never what the tray says.
type HelpSubmit struct {
	ID          string   `json:"id"`
	User        string   `json:"user"`
	Session     int      `json:"session"`
	Text        string   `json:"text"`
	Screenshots [][]byte `json:"screenshots,omitempty"`
}

// HelpSubmitAnswer acknowledges a request.
type HelpSubmitAnswer struct {
	Reference string `json:"reference"`
}

// HelpConnectAnswer is the person's answer to a HelpConnectAsk.
type HelpConnectAnswer struct {
	ID     string `json:"id"`
	Answer string `json:"answer"`
	User   string `json:"user"`
}
