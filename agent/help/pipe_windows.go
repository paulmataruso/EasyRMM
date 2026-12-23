package help

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// pipeSDDL lets SYSTEM and Administrators do everything and denies network
// logons. Interactive users may read and write (0x12019B) but not create an
// instance of the pipe, so no user program can serve it.
const pipeSDDL = "D:P(D;;GA;;;NU)(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x12019b;;;IU)"

var (
	kernel32           = windows.NewLazySystemDLL("kernel32.dll")
	getClientSessionID = kernel32.NewProc("GetNamedPipeClientSessionId")
)

// TrayProgram is the one program the pipe answers: the EasyPatch agent's
// tray in its administrator-only folder (ADR-0070).
func TrayProgram() string {
	dir, err := windows.KnownFolderPath(windows.FOLDERID_ProgramFiles, 0)
	if err != nil {
		return ""
	}
	return filepath.Join(dir, "EasyPatch Agent", "EasyPatch.Agent.exe")
}

// Listener accepts trays on a named pipe.
type Listener struct {
	// Name is the pipe, PipeName outside tests. Program is the image a client
	// must run.
	Name    string
	Program string
}

// Listen serves trays until ctx ends. The first instance is created with
// FILE_FLAG_FIRST_PIPE_INSTANCE: if another process owns the name, the
// service serves nothing and says so.
func (l Listener) Listen(ctx context.Context, b *Broker) error {
	name, err := windows.UTF16PtrFromString(l.Name)
	if err != nil {
		return err
	}
	sd, err := windows.SecurityDescriptorFromString(pipeSDDL)
	if err != nil {
		return fmt.Errorf("help: the pipe's security: %w", err)
	}
	sa := &windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}
	stop, err := windows.CreateEvent(nil, 1, 0, nil)
	if err != nil {
		return err
	}
	defer func() { _ = windows.CloseHandle(stop) }()
	defer context.AfterFunc(ctx, func() { _ = windows.SetEvent(stop) })()
	// A new instance is made before the last one is dealt with, so that the
	// name always has one of the service's and is never free to be taken.
	create := func(first bool) (windows.Handle, error) {
		mode := uint32(windows.PIPE_ACCESS_DUPLEX | windows.FILE_FLAG_OVERLAPPED)
		if first {
			mode |= windows.FILE_FLAG_FIRST_PIPE_INSTANCE
		}
		return windows.CreateNamedPipe(name, mode, windows.PIPE_TYPE_BYTE|windows.PIPE_REJECT_REMOTE_CLIENTS,
			windows.PIPE_UNLIMITED_INSTANCES, 64<<10, 64<<10, 0, sa)
	}
	h, err := create(true)
	if err != nil {
		return fmt.Errorf("help: creating the pipe: %w", err)
	}
	defer func() { _ = windows.CloseHandle(h) }()
	var open slots
	for ctx.Err() == nil {
		connected := connect(h, stop)
		if ctx.Err() != nil {
			break
		}
		next, err := create(false)
		if err != nil {
			b.Log.Warn("creating a Get help pipe instance failed", "error", err)
			_ = windows.DisconnectNamedPipe(h)
			select {
			case <-ctx.Done():
			case <-time.After(5 * time.Second):
			}
			continue
		}
		client := h
		h = next
		if connected != nil {
			b.Log.Debug("a tray did not connect", "error", connected)
			_ = windows.CloseHandle(client)
			continue
		}
		who, err := l.client(client)
		if err != nil {
			b.Log.Warn("refused a Get help connection", "error", err)
			_ = windows.CloseHandle(client)
			continue
		}
		if !open.take(who.Session) {
			_ = windows.CloseHandle(client)
			continue
		}
		f := os.NewFile(uintptr(client), l.Name)
		go func() {
			defer open.release(who.Session)
			b.Serve(ctx, f, who)
		}()
	}
	return nil
}

// connect waits for a client on an overlapped pipe instance, or for stop.
func connect(h, stop windows.Handle) error {
	done, err := windows.CreateEvent(nil, 1, 0, nil)
	if err != nil {
		return err
	}
	defer func() { _ = windows.CloseHandle(done) }()
	o := &windows.Overlapped{HEvent: done}
	err = windows.ConnectNamedPipe(h, o)
	switch {
	case err == nil, errors.Is(err, windows.ERROR_PIPE_CONNECTED):
		return nil
	case !errors.Is(err, windows.ERROR_IO_PENDING):
		return err
	}
	which, err := windows.WaitForMultipleObjects([]windows.Handle{done, stop}, false, windows.INFINITE)
	var n uint32
	if err != nil || which != windows.WAIT_OBJECT_0 {
		_ = windows.CancelIoEx(h, o)
		_ = windows.GetOverlappedResult(h, o, &n, true)
		return errors.New("help: stopping")
	}
	return windows.GetOverlappedResult(h, o, &n, false)
}

// client is who is on the other end, as Windows says: a process in a user's
// session that runs the tray program, and its account.
func (l Listener) client(h windows.Handle) (Who, error) {
	var session uint32
	if r, _, err := getClientSessionID.Call(uintptr(h), uintptr(unsafe.Pointer(&session))); r == 0 {
		return Who{}, fmt.Errorf("reading the client's session: %w", err)
	}
	if session == 0 {
		return Who{}, errors.New("a client in session 0")
	}
	var pid uint32
	if err := windows.GetNamedPipeClientProcessId(h, &pid); err != nil {
		return Who{}, fmt.Errorf("reading the client's process: %w", err)
	}
	p, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return Who{}, fmt.Errorf("opening the client's process: %w", err)
	}
	defer func() { _ = windows.CloseHandle(p) }()
	buf := make([]uint16, windows.MAX_LONG_PATH)
	n := uint32(len(buf))
	if err := windows.QueryFullProcessImageName(p, 0, &buf[0], &n); err != nil {
		return Who{}, fmt.Errorf("reading the client's program: %w", err)
	}
	image := windows.UTF16ToString(buf[:n])
	if l.Program == "" || !strings.EqualFold(filepath.Clean(image), filepath.Clean(l.Program)) {
		return Who{}, fmt.Errorf("a client that is not the tray: %s", image)
	}
	var token windows.Token
	if err := windows.OpenProcessToken(p, windows.TOKEN_QUERY, &token); err != nil {
		return Who{}, fmt.Errorf("opening the client's token: %w", err)
	}
	defer func() { _ = token.Close() }()
	u, err := token.GetTokenUser()
	if err != nil {
		return Who{}, fmt.Errorf("reading the client's user: %w", err)
	}
	account, domain, _, err := u.User.Sid.LookupAccount("")
	if err != nil {
		return Who{}, fmt.Errorf("naming the client's user: %w", err)
	}
	return Who{User: domain + `\` + account, Session: int(session)}, nil
}
