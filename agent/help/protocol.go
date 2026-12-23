// Package help is the EasyRMM agent's side of Get help (ADR-0121): a local
// pipe the trays connect to, and the calls that carry what a person sends to
// the server.
//
// The exchange is request and answer only: a tray asks where things stand,
// sends a request or answers a connect question, and the service answers.
// Which Windows user and session a tray belongs to comes from Windows, never
// from the tray.
package help

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// PipeName is where the service listens.
const PipeName = `\\.\pipe\EasyRMMHelp`

// MaxSmallFrame bounds every frame a tray sends but a submit, which is
// bounded by agentproto.MaxHelpSubmitBody.
const MaxSmallFrame = 16 << 10

// The types of a frame.
const (
	TypeState     = "state"
	TypeSubmit    = "submit"
	TypeSubmitted = "submitted"
	TypeAnswer    = "answer"
	TypeOK        = "ok"
	TypeError     = "error"
)

// Message is one frame: a 32-bit little-endian length and this as JSON.
type Message struct {
	Type string `json:"type"`

	// state, from the tray: the hash of the logo it holds, so that the
	// picture is not sent again.
	LogoHash string `json:"logoHash,omitempty"`

	// state, from the service.
	State *State `json:"state,omitempty"`

	// submit
	ID          string   `json:"id,omitempty"`
	Text        string   `json:"text,omitempty"`
	Screenshots [][]byte `json:"screenshots,omitempty"`

	// submitted
	Reference string `json:"reference,omitempty"`

	// answer
	AskID  string `json:"askId,omitempty"`
	Answer string `json:"answer,omitempty"`

	// error: a sentence for the person.
	Error string `json:"error,omitempty"`
}

// State is what one user's tray shows.
type State struct {
	Enabled        bool                           `json:"enabled"`
	Label          string                         `json:"label,omitempty"`
	Organization   string                         `json:"organization,omitempty"`
	Title          string                         `json:"title,omitempty"`
	Logo           string                         `json:"logo,omitempty"`
	LogoHash       string                         `json:"logoHash,omitempty"`
	ScreenshotDays int                            `json:"screenshotDays,omitempty"`
	Requests       []agentproto.HelpRequestStatus `json:"requests,omitempty"`
	Connect        *agentproto.HelpConnectAsk     `json:"connect,omitempty"`
}

var errFrame = errors.New("help: a frame that is not one")

// readFrame reads one message from a tray.
func readFrame(r io.Reader) (Message, error) {
	var head [4]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		return Message{}, err
	}
	n := binary.LittleEndian.Uint32(head[:])
	if n == 0 || n > agentproto.MaxHelpSubmitBody {
		return Message{}, errFrame
	}
	// The buffer grows as the bytes arrive, so that a length alone costs
	// nothing.
	body, err := io.ReadAll(io.LimitReader(r, int64(n)))
	if err != nil || len(body) != int(n) {
		return Message{}, errFrame
	}
	var m Message
	if err := json.Unmarshal(body, &m); err != nil {
		return Message{}, errFrame
	}
	if m.Type != TypeSubmit && n > MaxSmallFrame {
		return Message{}, errFrame
	}
	return m, nil
}

// writeFrame writes one message to a tray.
func writeFrame(w io.Writer, m Message) error {
	body, err := json.Marshal(m)
	if err != nil {
		return err
	}
	frame := make([]byte, 4+len(body))
	binary.LittleEndian.PutUint32(frame, uint32(len(body))) //nolint:gosec // bounded by what the server sends
	copy(frame[4:], body)
	_, err = w.Write(frame)
	return err
}
