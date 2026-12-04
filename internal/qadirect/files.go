package qadirect

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"unicode/utf8"
)

// ErrFile is a file message the relay or the runner refuses.
var ErrFile = errors.New("qadirect: a file message that is not allowed")

// checkFile is the stateless check of a file message: its shape and sizes.
func checkFile(msg []byte) error {
	if len(msg) < 2 {
		return ErrBadStruct
	}
	switch msg[1] {
	case FileBegin:
		if len(msg) > MaxSmall {
			return ErrTooBig
		}
		_, err := DecodeFileBegin(msg)
		return err
	case FileChunk:
		if len(msg) < 6 {
			return ErrBadStruct
		}
		if len(msg) > 6+MaxChunk {
			return ErrTooBig
		}
	case FileEnd, FileAbort:
		if len(msg) != 6 {
			return ErrBadStruct
		}
	default:
		return ErrBadStruct
	}
	return nil
}

// DecodeFileBegin reads a begin message and checks the name and size.
func DecodeFileBegin(msg []byte) (FileStart, error) {
	var b FileStart
	if len(msg) < 3 || msg[0] != TypeFile || msg[1] != FileBegin || json.Unmarshal(msg[2:], &b) != nil {
		return b, ErrBadStruct
	}
	if err := ValidName(b.Name); err != nil {
		return b, err
	}
	if b.Size < 0 || b.Size > MaxFileSize {
		return b, fmt.Errorf("%w: a size of %d bytes", ErrFile, b.Size)
	}
	return b, nil
}

// EncodeFile is a file message: an operation, a file id and the operation's data.
func EncodeFile(op byte, id uint32, data []byte) []byte {
	b := make([]byte, 6, 6+len(data))
	b[0], b[1] = TypeFile, op
	binary.BigEndian.PutUint32(b[2:], id)
	return append(b, data...)
}

// EncodeFileBegin is the message that starts a file.
func EncodeFileBegin(f FileStart) []byte {
	j, _ := json.Marshal(f)
	return append([]byte{TypeFile, FileBegin}, j...)
}

// FileID is the id of a chunk, end or abort message.
func FileID(msg []byte) (uint32, bool) {
	if len(msg) < 6 || msg[0] != TypeFile {
		return 0, false
	}
	return binary.BigEndian.Uint32(msg[2:]), true
}

// reserved are the names Windows will not make a file of.
var reserved = map[string]bool{"con": true, "prn": true, "aux": true, "nul": true}

// ValidName says a file name is safe to create in a folder: a plain name, no
// folders, no control characters, nothing Windows treats as a device, no
// trailing dot or space.
func ValidName(n string) error {
	bad := func(why string) error { return fmt.Errorf("%w: a name that %s", ErrFile, why) }
	switch {
	case n == "" || len(n) > 120 || !utf8.ValidString(n):
		return bad("is empty, too long or not text")
	case strings.ContainsAny(n, `/\:*?"<>|`) || n == "." || n == "..":
		return bad("names a folder or has a forbidden character")
	case strings.HasSuffix(n, ".") || strings.HasSuffix(n, " ") || strings.HasPrefix(n, " "):
		return bad("ends or starts with a dot or space")
	}
	for _, r := range n {
		if r < 0x20 || r == 0x7f {
			return bad("has a control character")
		}
	}
	stem := strings.ToLower(n)
	if i := strings.IndexByte(stem, '.'); i >= 0 {
		stem = stem[:i]
	}
	if reserved[stem] || (len(stem) == 4 && (strings.HasPrefix(stem, "com") || strings.HasPrefix(stem, "lpt")) && stem[3] >= '0' && stem[3] <= '9') {
		return bad("is a Windows device name")
	}
	return nil
}

// Meter follows the files and clipboard messages one session carries, for the
// ceilings and for the audit. It is the relay's only state about content: it
// reads sizes and names, never data. A Meter is for one goroutine.
type Meter struct {
	mu         sync.Mutex
	open       map[uint32]*openFile
	known      map[uint32]openFile
	acked      map[uint32]bool
	Files      int
	FileBytes  int64
	ClipIn     int
	ClipOut    int
	ClipBytes  int64
	totalAdded int64
}

type openFile struct {
	name string
	size int64
	got  int64
}

// Done is a file the technician finished sending.
type Done struct {
	Name  string
	Bytes int64
}

// ViewerMessage records a message from the viewer (already passed by Check).
// It returns a Done when a file ended, and an error when a ceiling or the
// order of operations is broken: the viewer is then cut off.
func (m *Meter) ViewerMessage(msg []byte) (*Done, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if len(msg) == 0 {
		return nil, ErrEmpty
	}
	switch msg[0] {
	case TypeClipSet:
		m.ClipIn++
		m.ClipBytes += int64(len(msg) - 1)
		return nil, nil
	case TypeFile:
	default:
		return nil, nil
	}
	if len(msg) < 2 {
		return nil, ErrBadStruct
	}
	if m.open == nil {
		m.open = map[uint32]*openFile{}
	}
	if msg[1] == FileBegin {
		b, err := DecodeFileBegin(msg)
		if err != nil {
			return nil, err
		}
		if m.open[b.ID] != nil || len(m.open) >= 4 || m.Files >= MaxSessionFiles || m.totalAdded+b.Size > MaxSessionBytes {
			return nil, fmt.Errorf("%w: over the session's file ceiling", ErrFile)
		}
		m.Files++
		m.totalAdded += b.Size
		m.open[b.ID] = &openFile{name: b.Name, size: b.Size}
		return nil, nil
	}
	id, _ := FileID(msg)
	f := m.open[id]
	if f == nil {
		return nil, fmt.Errorf("%w: data for a file that was not begun", ErrFile)
	}
	switch msg[1] {
	case FileChunk:
		f.got += int64(len(msg) - 6)
		if f.got > f.size {
			return nil, fmt.Errorf("%w: more data than the file's size", ErrFile)
		}
	case FileEnd:
		delete(m.open, id)
		m.remember(id, f)
		m.FileBytes += f.got
		if f.got != f.size {
			return nil, fmt.Errorf("%w: %d bytes arrived, the file said %d", ErrFile, f.got, f.size)
		}
		return &Done{Name: f.name, Bytes: f.got}, nil
	case FileAbort:
		delete(m.open, id)
		m.remember(id, f)
		m.FileBytes += f.got
	}
	return nil, nil
}

func (m *Meter) remember(id uint32, f *openFile) {
	if m.known == nil {
		m.known = map[uint32]openFile{}
	}
	m.known[id] = *f
}

// Ack is what the runner said about a file, with the name and size the
// technician announced.
type Ack struct {
	Name   string
	Bytes  int64
	State  string
	Detail string
}

// RunnerMessage records a message from the runner (already passed by
// Check): clipboard going out, and the answer about a file, which it returns.
func (m *Meter) RunnerMessage(msg []byte) *Ack {
	m.mu.Lock()
	defer m.mu.Unlock()
	if len(msg) == 0 {
		return nil
	}
	switch msg[0] {
	case TypeClip:
		m.ClipOut++
		m.ClipBytes += int64(len(msg) - 1)
	case TypeFileAck:
		var st FileStatus
		if json.Unmarshal(msg[1:], &st) != nil {
			return nil
		}
		// Only the first answer about a file the technician began counts: a
		// runner that repeats itself or names files that were never sent does
		// not make the server write audit lines.
		f, known := m.known[st.ID]
		if o := m.open[st.ID]; o != nil {
			f, known = *o, true
		}
		if !known || m.acked[st.ID] {
			return nil
		}
		if m.acked == nil {
			m.acked = map[uint32]bool{}
		}
		m.acked[st.ID] = true
		return &Ack{Name: f.name, Bytes: f.got, State: st.State, Detail: st.Detail}
	}
	return nil
}

// Totals are the counts for the audit line that ends a view.
func (m *Meter) Totals() map[string]any {
	m.mu.Lock()
	defer m.mu.Unlock()
	return map[string]any{"files": m.Files, "fileBytes": m.FileBytes, "clipboardIn": m.ClipIn, "clipboardOut": m.ClipOut}
}
