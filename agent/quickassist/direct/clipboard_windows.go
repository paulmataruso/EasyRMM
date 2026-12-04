//go:build windows

package direct

import (
	"errors"
	"runtime"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

var (
	kernel32 = windows.NewLazySystemDLL("kernel32.dll")

	procOpenClipboard    = user32.NewProc("OpenClipboard")
	procCloseClipboard   = user32.NewProc("CloseClipboard")
	procEmptyClipboard   = user32.NewProc("EmptyClipboard")
	procGetClipboardData = user32.NewProc("GetClipboardData")
	procSetClipboardData = user32.NewProc("SetClipboardData")
	procGlobalAlloc      = kernel32.NewProc("GlobalAlloc")
	procGlobalFree       = kernel32.NewProc("GlobalFree")
	procGlobalLock       = kernel32.NewProc("GlobalLock")
	procGlobalUnlock     = kernel32.NewProc("GlobalUnlock")
	procGlobalSize       = kernel32.NewProc("GlobalSize")
)

const (
	cfUnicodeText = 13
	gmemMoveable  = 0x2
)

// winClipboard is the user's text clipboard.
type winClipboard struct{}

// NewClipboard is the clipboard of this computer.
func NewClipboard() Clipboard { return winClipboard{} }

// open takes the clipboard, which another program may hold for a moment.
func openClipboard() error {
	for range 20 {
		if r, _, _ := procOpenClipboard.Call(0); r != 0 {
			return nil
		}
		time.Sleep(10 * time.Millisecond)
	}
	return errors.New("the clipboard is in use by another program")
}

// Text is the clipboard's text, with line ends as "\n"; empty when it holds
// something else.
func (winClipboard) Text() (string, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if err := openClipboard(); err != nil {
		return "", err
	}
	defer func() { _, _, _ = procCloseClipboard.Call() }()
	h, _, _ := procGetClipboardData.Call(cfUnicodeText)
	if h == 0 {
		return "", nil
	}
	size, _, _ := procGlobalSize.Call(h)
	p, _, _ := procGlobalLock.Call(h)
	if p == 0 {
		return "", errors.New("the clipboard could not be read")
	}
	defer func() { _, _, _ = procGlobalUnlock.Call(h) }()
	n := int(size / 2)
	if n > qadirect.MaxClip {
		return "", errors.New("the clipboard holds more text than a session carries")
	}
	u := unsafe.Slice((*uint16)(ptr(p)), n) //nolint:gosec // the locked block, its own size
	end := 0
	for end < len(u) && u[end] != 0 {
		end++
	}
	return strings.ReplaceAll(windows.UTF16ToString(u[:end]), "\r\n", "\n"), nil
}

// SetText replaces the clipboard with the text.
func (winClipboard) SetText(s string) error {
	u, err := windows.UTF16FromString(strings.ReplaceAll(strings.ReplaceAll(s, "\r\n", "\n"), "\n", "\r\n"))
	if err != nil {
		return err // a NUL in the text
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	size := uintptr(len(u)) * 2
	h, _, _ := procGlobalAlloc.Call(gmemMoveable, size)
	if h == 0 {
		return errors.New("no memory for the clipboard")
	}
	p, _, _ := procGlobalLock.Call(h)
	if p == 0 {
		_, _, _ = procGlobalFree.Call(h)
		return errors.New("the clipboard could not be written")
	}
	copy(unsafe.Slice((*uint16)(ptr(p)), len(u)), u) //nolint:gosec // the block allocated above
	_, _, _ = procGlobalUnlock.Call(h)
	if err := openClipboard(); err != nil {
		_, _, _ = procGlobalFree.Call(h)
		return err
	}
	defer func() { _, _, _ = procCloseClipboard.Call() }()
	_, _, _ = procEmptyClipboard.Call()
	if r, _, _ := procSetClipboardData.Call(cfUnicodeText, h); r == 0 {
		_, _, _ = procGlobalFree.Call(h)
		return errors.New("the clipboard did not take the text")
	}
	return nil // the system owns the block now
}
