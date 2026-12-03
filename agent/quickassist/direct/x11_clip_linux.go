//go:build linux

package direct

import (
	"encoding/binary"
	"errors"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/jezek/xgb"
	"github.com/jezek/xgb/xproto"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

// The X11 clipboard: reading asks the owner of CLIPBOARD to convert it to
// UTF-8 text; writing makes a hidden window the owner and answers requests
// for it. Text only; a clipboard too large for one property (it would need
// the INCR protocol) is not sent.

// x11ClipMax is the most text one property carries here, below the request
// size every X server accepts.
const x11ClipMax = 200 << 10

type x11Clipboard struct {
	c      *xgb.Conn
	win    xproto.Window
	root   xproto.Window
	atoms  struct{ clipboard, utf8, targets, str, prop, incr xproto.Atom }
	mu     sync.Mutex // one request at a time
	own    sync.Mutex
	text   string
	notify chan xproto.SelectionNotifyEvent
}

// NewClipboard is the X11 clipboard; nil where it cannot be reached.
func NewClipboard() Clipboard {
	c, scr, err := openX11()
	if err != nil {
		return nil
	}
	x := &x11Clipboard{c: c, root: scr.Root, notify: make(chan xproto.SelectionNotifyEvent, 4)}
	id, err := xproto.NewWindowId(c)
	if err != nil {
		c.Close()
		return nil
	}
	x.win = id
	if xproto.CreateWindowChecked(c, 0, id, scr.Root, 0, 0, 1, 1, 0, xproto.WindowClassInputOnly, 0, 0, nil).Check() != nil {
		c.Close()
		return nil
	}
	intern := func(name string) xproto.Atom {
		r, err := xproto.InternAtom(c, false, uint16(len(name)), name).Reply() //nolint:gosec // short literals
		if err != nil {
			return 0
		}
		return r.Atom
	}
	x.atoms.clipboard, x.atoms.utf8, x.atoms.targets = intern("CLIPBOARD"), intern("UTF8_STRING"), intern("TARGETS")
	x.atoms.str, x.atoms.prop, x.atoms.incr = intern("STRING"), intern("EASYRMM_CLIPBOARD"), intern("INCR")
	if x.atoms.clipboard == 0 || x.atoms.utf8 == 0 || x.atoms.prop == 0 {
		c.Close()
		return nil
	}
	go x.events()
	return x
}

func (x *x11Clipboard) events() {
	for {
		ev, err := x.c.WaitForEvent()
		if ev == nil && err == nil {
			return
		}
		switch e := ev.(type) {
		case xproto.SelectionNotifyEvent:
			select {
			case x.notify <- e:
			default:
			}
		case xproto.SelectionRequestEvent:
			x.serve(e)
		}
	}
}

// serve answers another program's request for what this runner put on the clipboard.
func (x *x11Clipboard) serve(e xproto.SelectionRequestEvent) {
	x.own.Lock()
	text := x.text
	x.own.Unlock()
	prop := e.Property
	if prop == 0 {
		prop = e.Target
	}
	ok := true
	switch e.Target {
	case x.atoms.targets:
		list := []byte{}
		for _, a := range []xproto.Atom{x.atoms.targets, x.atoms.utf8, x.atoms.str} {
			list = binary.LittleEndian.AppendUint32(list, uint32(a))
		}
		xproto.ChangeProperty(x.c, xproto.PropModeReplace, e.Requestor, prop, xproto.AtomAtom, 32, 3, list)
	case x.atoms.utf8, x.atoms.str:
		xproto.ChangeProperty(x.c, xproto.PropModeReplace, e.Requestor, prop, e.Target, 8, u32of(len(text)), []byte(text))
	default:
		ok = false
	}
	n := xproto.SelectionNotifyEvent{Time: e.Time, Requestor: e.Requestor, Selection: e.Selection, Target: e.Target}
	if ok {
		n.Property = prop
	}
	xproto.SendEvent(x.c, false, e.Requestor, 0, string(n.Bytes()))
}

func u32of(n int) uint32 { return uint32(max(int64(0), min(int64(n), 1<<31))) } //nolint:gosec // clamped

// Text reads the clipboard as text.
func (x *x11Clipboard) Text() (string, error) {
	x.mu.Lock()
	defer x.mu.Unlock()
	for len(x.notify) > 0 {
		<-x.notify
	}
	// Our own text is read straight back.
	if r, err := xproto.GetSelectionOwner(x.c, x.atoms.clipboard).Reply(); err == nil && r.Owner == x.win {
		x.own.Lock()
		defer x.own.Unlock()
		return x.text, nil
	}
	xproto.ConvertSelection(x.c, x.win, x.atoms.clipboard, x.atoms.utf8, x.atoms.prop, xproto.TimeCurrentTime)
	select {
	case n := <-x.notify:
		if n.Property == 0 {
			return "", nil // the owner has no text
		}
	case <-time.After(2 * time.Second):
		return "", errors.New("the program that owns the clipboard did not answer")
	}
	r, err := xproto.GetProperty(x.c, true, x.win, x.atoms.prop, xproto.GetPropertyTypeAny, 0, x11ClipMax/4+1).Reply()
	if err != nil {
		return "", err
	}
	if r.Type == x.atoms.incr || r.BytesAfter > 0 || len(r.Value) > qadirect.MaxClip {
		return "", errors.New("the clipboard holds more text than a session carries")
	}
	if !utf8.Valid(r.Value) {
		return "", nil
	}
	return strings.ReplaceAll(string(r.Value), "\r\n", "\n"), nil
}

// SetText makes the text the clipboard.
func (x *x11Clipboard) SetText(s string) error {
	if len(s) > x11ClipMax {
		return errors.New("the text is too large for the clipboard here")
	}
	x.own.Lock()
	x.text = s
	x.own.Unlock()
	xproto.SetSelectionOwner(x.c, x.win, x.atoms.clipboard, xproto.TimeCurrentTime)
	r, err := xproto.GetSelectionOwner(x.c, x.atoms.clipboard).Reply()
	if err != nil || r.Owner != x.win {
		return errors.New("the clipboard did not accept the text")
	}
	return nil
}

// Close ends the connection; the text this runner put on the clipboard goes with it.
func (x *x11Clipboard) Close() error { x.c.Close(); return nil }
