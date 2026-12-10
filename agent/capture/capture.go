// Package capture runs packet captures for the console (ADR-0110): tcpdump on
// Linux, pktmon on Windows, both from the system and neither bundled. The
// agent keeps a capture inside the duration and size the server asked for, runs
// the tool at a low priority, and uploads the finished file to the server in
// gzip chunks that resume where the server stopped. One capture runs at a time.
package capture

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Server is the agent's side of the signed capture calls; *client.Client
// satisfies it through an adapter in the agent's main package.
type Server interface {
	// Status says what state the server wants and how much of the file it holds.
	Status(ctx context.Context, id string) (agentproto.CaptureStatus, error)
	// Chunk posts one gzip chunk that starts at offset of the file.
	Chunk(ctx context.Context, id string, offset int64, gz []byte) error
	// Done closes the capture.
	Done(ctx context.Context, id string, d agentproto.CaptureDone) error
}

// Manager runs captures on this computer.
type Manager struct {
	// Dir is the folder captures are written to (under the agent's state);
	// it is emptied of old captures when a capture starts.
	Dir string
	// Server is where captures are uploaded.
	Server Server
	// Log receives the agent's own messages, never packet contents.
	Log *slog.Logger
	// GOOS is "linux" or "windows"; tests set it, the agent leaves it empty.
	GOOS string

	// Tool paths, found on the PATH or in System32 when empty.
	Tcpdump, Pktmon string
	// Install installs tcpdump when it is missing (apt or dnf); nil uses the
	// system's package manager.
	Install func(ctx context.Context) error

	// Tuning that tests shorten.
	PollEvery time.Duration
	// Unit is the length of a "second" of the duration; tests shorten it.
	Unit       time.Duration
	StopGrace  time.Duration
	RetryDelay time.Duration

	running atomic.Bool
}

func (m *Manager) goos() string {
	if m.GOOS != "" {
		return m.GOOS
	}
	return runtimeGOOS
}

func (m *Manager) poll() time.Duration {
	if m.PollEvery > 0 {
		return m.PollEvery
	}
	return 3 * time.Second
}

func (m *Manager) logger() *slog.Logger {
	if m.Log != nil {
		return m.Log
	}
	return slog.New(slog.NewTextHandler(io.Discard, nil))
}

// Check validates the parameters of a capture for a platform; the server
// checks them too, so that a refusal reaches the person at once.
func Check(p agentproto.CaptureRunParams, goos string) error { return agentproto.CheckCapture(p, goos) }

// bpfExpr is the capture filter the simple fields mean, for tcpdump.
func bpfExpr(p agentproto.CaptureRunParams) string {
	if p.BPF != "" {
		return p.BPF
	}
	var parts []string
	if p.Host != "" {
		if strings.Contains(p.Host, "/") {
			parts = append(parts, "net "+p.Host)
		} else {
			parts = append(parts, "host "+p.Host)
		}
	}
	if p.Port != 0 {
		parts = append(parts, fmt.Sprintf("port %d", p.Port))
	}
	if p.Protocol != "" {
		parts = append(parts, p.Protocol)
	}
	return strings.Join(parts, " and ")
}

// Run captures as p says and uploads the file. It returns the one result line
// of a native job. ctx ends the capture early (the job's time ran out or the
// agent is stopping).
func (m *Manager) Run(ctx context.Context, p agentproto.CaptureRunParams) string {
	fail := func(code, msg string) string {
		return agentproto.NativeResult(agentproto.NativeCaptureVersion, nil, code, msg)
	}
	if err := Check(p, m.goos()); err != nil {
		m.report(p.CaptureID, agentproto.CaptureDone{Error: capFirst(err.Error())})
		return fail("invalid", capFirst(err.Error())+".")
	}
	if !m.running.CompareAndSwap(false, true) {
		return fail("busy", "A capture is already running on this computer.")
	}
	defer m.running.Store(false)

	dir := filepath.Join(m.Dir, p.CaptureID)
	if err := m.prepare(dir); err != nil {
		m.report(p.CaptureID, agentproto.CaptureDone{Error: "The agent could not make a folder for the capture."})
		return fail("folder", "The agent could not make a folder for the capture.")
	}
	defer func() { _ = os.RemoveAll(dir) }()

	var res captured
	var err error
	if m.goos() == "windows" {
		res, err = m.runPktmon(ctx, dir, p)
	} else {
		res, err = m.runTcpdump(ctx, dir, p)
	}
	if err != nil {
		msg := capFirst(err.Error())
		m.report(p.CaptureID, agentproto.CaptureDone{Error: msg})
		return fail("capture", msg+".")
	}
	if ctx.Err() != nil {
		m.report(p.CaptureID, agentproto.CaptureDone{Error: "The capture job was stopped before it finished."})
		return fail("canceled", "The capture job was stopped before it finished.")
	}
	sum, size, err := hashFile(res.file)
	if err != nil {
		m.report(p.CaptureID, agentproto.CaptureDone{Error: "The capture file could not be read."})
		return fail("read", "The capture file could not be read.")
	}
	if size == 0 {
		m.report(p.CaptureID, agentproto.CaptureDone{Error: "The capture file is empty."})
		return fail("empty", "The capture file is empty.")
	}
	if err := m.upload(ctx, p.CaptureID, res.file, size); err != nil {
		msg := "The capture could not be sent to the server: " + err.Error()
		m.report(p.CaptureID, agentproto.CaptureDone{Error: msg})
		return fail("upload", msg+".")
	}
	done := agentproto.CaptureDone{Size: size, SHA256: sum, Packets: res.packets, Ended: res.ended}
	if err := m.Server.Done(ctx, p.CaptureID, done); err != nil {
		return fail("done", "The server did not accept the finished capture: "+err.Error()+".")
	}
	return agentproto.NativeResult(agentproto.NativeCaptureVersion,
		agentproto.CaptureRunResult{Bytes: size, SHA256: sum, Packets: res.packets, Ended: res.ended}, "", "")
}

// captured is a finished capture's file and how it ended.
type captured struct {
	file    string
	packets int64
	ended   string // duration, size, stopped
}

func (m *Manager) prepare(dir string) error {
	// Captures a crashed agent left are not wanted.
	if entries, err := os.ReadDir(m.Dir); err == nil {
		for _, e := range entries {
			_ = os.RemoveAll(filepath.Join(m.Dir, e.Name()))
		}
	}
	return os.MkdirAll(dir, 0o700)
}

// report tells the server a capture failed; best effort.
func (m *Manager) report(id string, d agentproto.CaptureDone) {
	if m.Server == nil || id == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if err := m.Server.Done(ctx, id, d); err != nil {
		m.logger().Warn("capture: telling the server the capture failed did not work", "error", err)
	}
}

func hashFile(path string) (string, int64, error) {
	f, err := os.Open(path) //nolint:gosec // the capture file the agent just made
	if err != nil {
		return "", 0, err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return "", 0, err
	}
	return hex.EncodeToString(h.Sum(nil)), n, nil
}

func capFirst(s string) string {
	s = strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(s), "."))
	if s == "" {
		return s
	}
	return strings.ToUpper(s[:1]) + s[1:]
}

// stopper watches a running capture and says why it must end. It returns when
// the capture should stop: the duration passed, the size was reached (sizeOf
// non-nil), the server asked to stop, or ctx ended.
func (m *Manager) watch(ctx context.Context, id string, p agentproto.CaptureRunParams, sizeOf func() int64, exited <-chan struct{}) string {
	unit := m.Unit
	if unit == 0 {
		unit = time.Second
	}
	deadline := time.NewTimer(time.Duration(p.DurationSeconds) * unit)
	defer deadline.Stop()
	size := time.NewTicker(500 * time.Millisecond)
	defer size.Stop()
	srv := time.NewTicker(m.poll())
	defer srv.Stop()
	for {
		select {
		case <-ctx.Done():
			return "stopped"
		case <-exited:
			return "exited"
		case <-deadline.C:
			return "duration"
		case <-size.C:
			if sizeOf != nil && sizeOf() >= p.MaxBytes {
				return "size"
			}
		case <-srv.C:
			sctx, cancel := context.WithTimeout(ctx, 10*time.Second)
			st, err := m.Server.Status(sctx, id)
			cancel()
			if err == nil && st.State != agentproto.CaptureStateRunning && st.State != agentproto.CaptureStateStarting {
				return "stopped"
			}
		}
	}
}
