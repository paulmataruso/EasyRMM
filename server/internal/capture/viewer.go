package capture

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// The viewer talks to sharkd, Wireshark's JSON-RPC daemon, which runs in the
// pcapview container: no network, a read-only root, the capture folder
// mounted read-only, and a Unix socket in a folder the server shares. sharkd
// forks a process for each connection; the server keeps one connection for
// each open capture and relays a fixed set of requests to it. The browser
// never reaches sharkd, and it cannot name a file: the server alone sends
// "load", with the path of a capture the person may read.
//
// sharkd's requests, checked against Wireshark 4.0 and 4.6 (jsonrpc 2.0,
// newline-delimited): load {file}, status, the protocol summary, frames {filter, skip,
// limit}, frame {frame, proto, bytes}, check {filter|field}, complete {field},
// follow {follow, filter}.

// Viewer limits.
const (
	// IdleAfter closes a capture's sharkd connection when nobody used it.
	IdleAfter = 10 * time.Minute
	// MaxSessions is how many captures may be open at once.
	MaxSessions = 8
	// RequestTimeout bounds one request.
	RequestTimeout = 60 * time.Second
	// MaxFrames is the most rows one frames request returns.
	MaxFrames = 500
	// maxReply bounds one reply line.
	maxReply = 16 << 20
)

// MethodSummary is sharkd's request for the protocols of a capture and its time span; sharkd spells it this way.
const MethodSummary = "analyse" //nolint:misspell // sharkd's own name

// ContainerDir is where the pcapview container sees the capture folder.
const ContainerDir = "/captures"

// ViewerError is an error sharkd answered (a display filter that does not
// parse, for one).
type ViewerError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *ViewerError) Error() string { return e.Message }

// Viewer relays requests to sharkd.
type Viewer struct {
	// Dial opens a connection to sharkd; the default dials Socket.
	Dial   func(ctx context.Context) (net.Conn, error)
	Socket string
	// Prefix is where sharkd sees the capture folder; ContainerDir unless a test says otherwise.
	Prefix string
	// Idle and Max override IdleAfter and MaxSessions in tests.
	Idle time.Duration
	Max  int

	mu       sync.Mutex
	sessions map[uuid.UUID]*session
	now      func() time.Time
}

type session struct {
	mu   sync.Mutex
	conn net.Conn
	r    *bufio.Reader
	next int
	last time.Time
}

// NewViewer returns a Viewer for the sharkd socket at socket.
func NewViewer(socket string) *Viewer {
	return &Viewer{Socket: socket, sessions: map[uuid.UUID]*session{}, now: time.Now}
}

func (v *Viewer) dial(ctx context.Context) (net.Conn, error) {
	if v.Dial != nil {
		return v.Dial(ctx)
	}
	var d net.Dialer
	return d.DialContext(ctx, "unix", v.Socket)
}

func (v *Viewer) max() int {
	if v.Max > 0 {
		return v.Max
	}
	return MaxSessions
}

func (v *Viewer) idle() time.Duration {
	if v.Idle > 0 {
		return v.Idle
	}
	return IdleAfter
}

// Request is one relayed request.
type Request struct {
	Method string         `json:"method"`
	Params map[string]any `json:"params,omitempty"`
}

var (
	followName = regexp.MustCompile(`^[A-Za-z0-9_-]{1,24}$`)
	// fieldName is a field or protocol name, as complete and check take it.
	fieldName = regexp.MustCompile(`^[A-Za-z0-9_.-]{0,200}$`)
)

const maxFilter = 2048

// Clean checks a request from the browser and returns the one the server
// sends: only the allowed methods and parameters pass, with their types
// checked and their sizes bounded.
func Clean(in Request) (Request, error) {
	out := Request{Method: in.Method, Params: map[string]any{}}
	p := in.Params
	bad := func(msg string) (Request, error) { return Request{}, apperr.Invalid("params", msg) }
	str := func(key string, max int) (string, bool) {
		v, ok := p[key]
		if !ok {
			return "", true
		}
		s, ok := v.(string)
		if !ok || len(s) > max || strings.ContainsAny(s, "\x00") {
			return "", false
		}
		return s, true
	}
	num := func(key string) (int, bool, bool) {
		v, ok := p[key]
		if !ok {
			return 0, false, true
		}
		f, ok := v.(float64)
		if !ok || f != float64(int(f)) || f < 0 || f > 1<<31 {
			return 0, true, false
		}
		return int(f), true, true
	}
	switch in.Method {
	case "status", MethodSummary:
	case "frames":
		f, ok := str("filter", maxFilter)
		if !ok {
			return bad("The display filter is not valid.")
		}
		if f != "" {
			out.Params["filter"] = f
		}
		skip, has, ok := num("skip")
		if !ok {
			return bad("The skip must be a whole number, zero or more.")
		}
		// skip is an offset: zero or more is valid, and the first row is
		// asked for with 0. sharkd itself refuses a skip of 0 ("must be a
		// positive integer"), so the default is sent by leaving it out.
		if has && skip > 0 {
			out.Params["skip"] = skip
		}
		limit, has, ok := num("limit")
		if !ok {
			return bad("The limit must be a whole number, zero or more.")
		}
		// sharkd refuses a limit of 0 as well: none given or 0 is the most.
		if !has || limit == 0 || limit > MaxFrames {
			limit = MaxFrames
		}
		out.Params["limit"] = limit
	case "frame":
		n, has, ok := num("frame")
		if !ok || !has || n < 1 {
			return bad("Give the frame number.")
		}
		out.Params["frame"] = n
		out.Params["proto"] = true
		out.Params["bytes"] = true
	case "check":
		f, ok1 := str("filter", maxFilter)
		fld, ok2 := str("field", 200)
		if !ok1 || !ok2 || (f == "" && fld == "") {
			return bad("Give a filter or a field.")
		}
		if f != "" {
			out.Params["filter"] = f
		}
		if fld != "" {
			if !fieldName.MatchString(fld) {
				return bad("The field is not valid.")
			}
			out.Params["field"] = fld
		}
	case "complete":
		fld, ok := str("field", 200)
		if !ok || !fieldName.MatchString(fld) {
			return bad("The field is not valid.")
		}
		out.Params["field"] = fld
	case "follow":
		fo, ok1 := str("follow", 24)
		f, ok2 := str("filter", maxFilter)
		if !ok1 || !ok2 || !followName.MatchString(fo) || f == "" {
			return bad("Give the stream to follow.")
		}
		out.Params["follow"], out.Params["filter"] = fo, f
	default:
		return bad("That request is not available.")
	}
	return out, nil
}

// Do sends a cleaned request to sharkd for the capture at path, opening the
// file first when the capture is not open.
func (v *Viewer) Do(ctx context.Context, id uuid.UUID, path string, req Request) (json.RawMessage, error) {
	s, err := v.session(ctx, id, path)
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	raw, err := s.call(ctx, req.Method, req.Params)
	s.last = v.now()
	var ve *ViewerError
	if err != nil && !errors.As(err, &ve) {
		v.drop(id, s)
		return nil, apperr.Unavailable("viewer_unavailable", "The packet viewer did not answer. Try opening the capture again.")
	}
	return raw, err
}

func (v *Viewer) session(ctx context.Context, id uuid.UUID, path string) (*session, error) {
	v.mu.Lock()
	if s, ok := v.sessions[id]; ok {
		v.mu.Unlock()
		return s, nil
	}
	if len(v.sessions) >= v.max() {
		v.mu.Unlock()
		return nil, apperr.Unavailable("viewer_busy", "Too many captures are open in the viewer. Close one, or wait a few minutes.")
	}
	v.mu.Unlock()
	conn, err := v.dial(ctx)
	if err != nil {
		return nil, apperr.Unavailable("viewer_unavailable", "The packet viewer is not running.")
	}
	s := &session{conn: conn, r: bufio.NewReaderSize(conn, 64<<10), last: v.now()}
	prefix := v.Prefix
	if prefix == "" {
		prefix = ContainerDir
	}
	file := prefix + "/" + filepath.Base(path)
	if _, err := s.call(ctx, "load", map[string]any{"file": file}); err != nil {
		_ = conn.Close()
		var ve *ViewerError
		if errors.As(err, &ve) {
			return nil, apperr.Unavailable("viewer_load", "The viewer could not read the capture: "+ve.Message)
		}
		return nil, apperr.Unavailable("viewer_unavailable", "The packet viewer did not answer.")
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	if old, ok := v.sessions[id]; ok { // another request opened it meanwhile
		_ = conn.Close()
		return old, nil
	}
	v.sessions[id] = s
	return s, nil
}

func (s *session) call(ctx context.Context, method string, params map[string]any) (json.RawMessage, error) {
	s.next++
	req := map[string]any{"jsonrpc": "2.0", "id": s.next, "method": method}
	if len(params) > 0 {
		req["params"] = params
	}
	b, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	deadline := time.Now().Add(RequestTimeout)
	if d, ok := ctx.Deadline(); ok && d.Before(deadline) {
		deadline = d
	}
	_ = s.conn.SetDeadline(deadline)
	if _, err := s.conn.Write(append(b, '\n')); err != nil {
		return nil, err
	}
	for {
		line, err := readLine(s.r)
		if err != nil {
			return nil, err
		}
		var rep struct {
			ID     int             `json:"id"`
			Result json.RawMessage `json:"result"`
			Error  *ViewerError    `json:"error"`
		}
		if err := json.Unmarshal(line, &rep); err != nil {
			return nil, fmt.Errorf("sharkd: %w", err)
		}
		if rep.ID != s.next {
			continue // sharkd also prints notes; only our reply counts
		}
		if rep.Error != nil {
			return nil, rep.Error
		}
		return rep.Result, nil
	}
}

func readLine(r *bufio.Reader) ([]byte, error) {
	var out []byte
	for {
		part, err := r.ReadSlice('\n')
		out = append(out, part...)
		if len(out) > maxReply {
			return nil, errors.New("sharkd: reply too large")
		}
		if err == nil {
			return out, nil
		}
		if !errors.Is(err, bufio.ErrBufferFull) {
			return nil, err
		}
	}
}

func (v *Viewer) drop(id uuid.UUID, s *session) {
	v.mu.Lock()
	if v.sessions[id] == s {
		delete(v.sessions, id)
	}
	v.mu.Unlock()
	_ = s.conn.Close()
}

// Close ends a capture's session (the capture was deleted, or the person
// closed it).
func (v *Viewer) Close(id uuid.UUID) {
	if v == nil {
		return
	}
	v.mu.Lock()
	s := v.sessions[id]
	delete(v.sessions, id)
	v.mu.Unlock()
	if s != nil {
		_ = s.conn.Close()
	}
}

// Sweep closes the sessions nobody used for the idle time.
func (v *Viewer) Sweep() {
	cutoff := v.now().Add(-v.idle())
	v.mu.Lock()
	var stale []*session
	for id, s := range v.sessions {
		if s.mu.TryLock() {
			if s.last.Before(cutoff) {
				delete(v.sessions, id)
				stale = append(stale, s)
			}
			s.mu.Unlock()
		}
	}
	v.mu.Unlock()
	for _, s := range stale {
		_ = s.conn.Close()
	}
}

// Run sweeps idle sessions every minute until ctx ends, and closes them all.
func (v *Viewer) Run(ctx context.Context) {
	t := time.NewTicker(time.Minute)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			v.mu.Lock()
			for id, s := range v.sessions {
				_ = s.conn.Close()
				delete(v.sessions, id)
			}
			v.mu.Unlock()
			return
		case <-t.C:
			v.Sweep()
		}
	}
}

// Open reports how many captures are open.
func (v *Viewer) Open() int {
	v.mu.Lock()
	defer v.mu.Unlock()
	return len(v.sessions)
}
