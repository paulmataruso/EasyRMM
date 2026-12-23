package help

import (
	"context"
	"io"
	"log/slog"
	"os"
	"strconv"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

// The pipe itself, on a real Windows. A test process is not in session 0 on a
// CI runner that runs as a service, so what the client check decides is
// asserted both ways.
func TestPipeRefusesAnotherProgramAndASecondServer(t *testing.T) {
	name := `\\.\pipe\EasyRMMHelpTest-` + strconv.Itoa(os.Getpid())
	b := New(&fakeServer{}, slog.New(slog.NewTextHandler(io.Discard, nil)))
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- Listener{Name: name, Program: `C:\nowhere\EasyPatch.Agent.exe`}.Listen(ctx, b)
	}()
	t.Cleanup(func() {
		cancel()
		select {
		case <-done:
		case <-time.After(10 * time.Second):
			t.Error("Listen did not stop")
		}
	})
	open := func() (windows.Handle, error) {
		p, err := windows.UTF16PtrFromString(name)
		if err != nil {
			return 0, err
		}
		return windows.CreateFile(p, windows.GENERIC_READ|windows.FILE_WRITE_DATA, 0, nil, windows.OPEN_EXISTING, 0, 0)
	}
	var h windows.Handle
	var err error
	for range 100 {
		if h, err = open(); err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if err != nil {
		t.Skipf("this account may not open the pipe (not interactive): %v", err)
	}
	f := os.NewFile(uintptr(h), name)
	defer func() { _ = f.Close() }()
	_ = writeFrame(f, Message{Type: TypeState})
	if m, err := readFrame(f); err == nil {
		t.Fatalf("a program that is not the tray was answered: %+v", m)
	}
	// Nobody else can serve the name while the service does.
	if err := (Listener{Name: name}).Listen(context.Background(), b); err == nil {
		t.Fatal("a second server took the name")
	}
}
