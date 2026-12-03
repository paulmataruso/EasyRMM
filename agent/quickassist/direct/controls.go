package direct

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

// Controls are the switches the user holds while a technician is attached
// (ADR-0095): pause everything, and allow or forbid the clipboard and files.
// The border on the user's screen shows them and changes them; the session
// reads them before every action. The technician can change none of them.
type Controls struct {
	mu     sync.Mutex
	paused bool
	clip   bool
	files  bool
}

// NewControls starts with clipboard and files allowed, as the consent text
// says, and nothing paused.
func NewControls() *Controls {
	return &Controls{clip: true, files: true}
}

// Paused says the user stopped the session for now: nothing is shown, no
// input, clipboard or file is taken.
func (c *Controls) Paused() bool { c.mu.Lock(); defer c.mu.Unlock(); return c.paused }

// Clipboard says the user allows the clipboard.
func (c *Controls) Clipboard() bool { c.mu.Lock(); defer c.mu.Unlock(); return c.clip && !c.paused }

// Files says the user allows files.
func (c *Controls) Files() bool { c.mu.Lock(); defer c.mu.Unlock(); return c.files && !c.paused }

// ClipboardOn and FilesOn are the switches themselves, which a pause does not
// change: the border shows them.
func (c *Controls) ClipboardOn() bool { c.mu.Lock(); defer c.mu.Unlock(); return c.clip }

// FilesOn is the files switch itself.
func (c *Controls) FilesOn() bool { c.mu.Lock(); defer c.mu.Unlock(); return c.files }

// SetPaused pauses or resumes.
func (c *Controls) SetPaused(v bool) { c.set(func() { c.paused = v }) }

// SetClipboard allows or forbids the clipboard.
func (c *Controls) SetClipboard(v bool) { c.set(func() { c.clip = v }) }

// SetFiles allows or forbids files.
func (c *Controls) SetFiles(v bool) { c.set(func() { c.files = v }) }

func (c *Controls) set(f func()) {
	c.mu.Lock()
	f()
	c.mu.Unlock()
}

// State is what the viewer is told.
func (c *Controls) State(secure bool, caps Caps) qadirect.Control {
	c.mu.Lock()
	defer c.mu.Unlock()
	return qadirect.Control{Secure: secure, Paused: c.paused, Clipboard: caps.Clipboard && c.clip, Files: caps.Files && c.files}
}

// Caps are the abilities this runner has on this system.
type Caps struct{ Clipboard, Files bool }

// Extras are the platform's abilities beside capture and input; each may be
// nil where the system has none.
type Extras struct {
	Overlay Overlay
	Cursor  CursorSource
	Clip    Clipboard
	Files   FileSink
}

// Close frees what the abilities hold (connections to the display).
func (x Extras) Close() {
	for _, v := range []any{x.Overlay, x.Cursor, x.Clip, x.Files} {
		if c, ok := v.(io.Closer); ok {
			_ = c.Close()
		}
	}
}

// ErrUnsupported is the answer of a system the engine is not built for; the
// session then uses MeshAgent and says so.
var ErrUnsupported = errors.New("the Direct engine is not built for this system")

// Overlay is the always-on-top "being controlled" border and bar the user
// sees while a technician is attached, with the pause switch (ADR-0095). Show
// returns once it is on screen, and an error when it could not be shown: the
// session then does not run, since control without the border is not allowed.
// Hide removes it. Both are called from the session's goroutine only.
type Overlay interface {
	Show(who string, c *Controls) error
	Hide()
}

// CursorSource says which shape the pointer has now, as a CSS cursor name.
type CursorSource interface {
	Shape() string
}

// Clipboard is the user's text clipboard.
type Clipboard interface {
	Text() (string, error)
	SetText(string) error
}

// FileSink receives the files the technician sends.
type FileSink interface {
	// Begin opens a file for writing; nothing is visible under its name
	// until Commit.
	Begin(name string, size int64) (PendingFile, error)
}

// PendingFile is a file being received.
type PendingFile interface {
	io.Writer
	// Commit makes the file appear and returns where it is.
	Commit() (path string, err error)
	// Abort removes what was written.
	Abort()
}

// FolderSink puts received files in a folder, under a name that never
// replaces a file that is already there.
type FolderSink struct{ Dir string }

// DefaultFolder is where the user finds received files: Downloads, in a
// folder of its own.
func DefaultFolder() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		home = os.TempDir()
	}
	return filepath.Join(home, "Downloads", "EasyRMM Quick Assist")
}

// Begin implements FileSink.
func (f FolderSink) Begin(name string, size int64) (PendingFile, error) {
	if err := qadirect.ValidName(name); err != nil {
		return nil, err
	}
	if size < 0 || size > qadirect.MaxFileSize {
		return nil, errors.New("the file is larger than a session may send")
	}
	if err := os.MkdirAll(f.Dir, 0o700); err != nil {
		return nil, fmt.Errorf("making the folder for received files: %w", err)
	}
	tmp, err := os.CreateTemp(f.Dir, ".receiving-*")
	if err != nil {
		return nil, err
	}
	return &folderFile{dir: f.Dir, name: name, f: tmp}, nil
}

type folderFile struct {
	dir, name string
	f         *os.File
	done      bool
}

func (p *folderFile) Write(b []byte) (int, error) { return p.f.Write(b) }

func (p *folderFile) Abort() {
	if p.done {
		return
	}
	p.done = true
	_ = p.f.Close()
	_ = os.Remove(p.f.Name())
}

func (p *folderFile) Commit() (string, error) {
	if p.done {
		return "", errors.New("the file was already closed")
	}
	p.done = true
	tmp := p.f.Name()
	if err := p.f.Close(); err != nil {
		_ = os.Remove(tmp)
		return "", err
	}
	stem, ext := p.name, ""
	if i := strings.LastIndexByte(p.name, '.'); i > 0 {
		stem, ext = p.name[:i], p.name[i:]
	}
	for n := 1; n < 1000; n++ {
		name := p.name
		if n > 1 {
			name = fmt.Sprintf("%s (%d)%s", stem, n, ext)
		}
		dst := filepath.Join(p.dir, name)
		// A hard link fails when the name exists, so a file is never replaced.
		if err := os.Link(tmp, dst); err == nil {
			_ = os.Remove(tmp)
			return dst, nil
		} else if !errors.Is(err, os.ErrExist) {
			// A file system without links: a rename that must not replace.
			if _, serr := os.Lstat(dst); serr == nil {
				continue
			}
			if rerr := os.Rename(tmp, dst); rerr != nil {
				_ = os.Remove(tmp)
				return "", rerr
			}
			return dst, nil
		}
	}
	_ = os.Remove(tmp)
	return "", errors.New("too many files of that name")
}
