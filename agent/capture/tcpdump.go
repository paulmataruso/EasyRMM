package capture

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

var runtimeGOOS = runtime.GOOS

var capturedLine = regexp.MustCompile(`(?m)^(\d+) packets? captured`)

// tcpdumpPath finds tcpdump, installing it when it is missing.
func (m *Manager) tcpdumpPath(ctx context.Context) (string, error) {
	if m.Tcpdump != "" {
		return m.Tcpdump, nil
	}
	if p, err := exec.LookPath("tcpdump"); err == nil {
		return p, nil
	}
	install := m.Install
	if install == nil {
		install = installTcpdump
	}
	m.logger().Info("capture: tcpdump is missing, installing it")
	if err := install(ctx); err != nil {
		return "", fmt.Errorf("tcpdump is not installed and could not be installed: %w", err)
	}
	p, err := exec.LookPath("tcpdump")
	if err != nil {
		return "", errors.New("tcpdump is still not found after the install")
	}
	return p, nil
}

// installTcpdump installs the distribution's tcpdump with apt or dnf.
func installTcpdump(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	var cmd *exec.Cmd
	switch {
	case have("apt-get"):
		cmd = exec.CommandContext(ctx, "apt-get", "install", "-y", "--no-install-recommends", "tcpdump") //nolint:gosec // fixed arguments
		cmd.Env = append(os.Environ(), "DEBIAN_FRONTEND=noninteractive")
	case have("dnf"):
		cmd = exec.CommandContext(ctx, "dnf", "install", "-y", "tcpdump") //nolint:gosec // fixed arguments
	case have("yum"):
		cmd = exec.CommandContext(ctx, "yum", "install", "-y", "tcpdump") //nolint:gosec // fixed arguments
	default:
		return errors.New("no supported package manager (apt, dnf) was found")
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		tail := out
		if len(tail) > 300 {
			tail = tail[len(tail)-300:]
		}
		return fmt.Errorf("%w: %s", err, bytes.TrimSpace(tail))
	}
	return nil
}

func have(name string) bool { _, err := exec.LookPath(name); return err == nil }

// tcpdumpArgs is the command line of a capture: the program's own options,
// then the filter after "--" so that it can never be read as an option.
func tcpdumpArgs(p agentproto.CaptureRunParams, file string) []string {
	args := []string{"-i", p.Interface, "-n", "-U", "-Z", "root", "-s", strconv.Itoa(p.SnapLen), "-w", file}
	if expr := bpfExpr(p); expr != "" {
		args = append(args, "--", expr)
	}
	return args
}

func (m *Manager) runTcpdump(ctx context.Context, dir string, p agentproto.CaptureRunParams) (captured, error) {
	path, err := m.tcpdumpPath(ctx)
	if err != nil {
		return captured{}, err
	}
	file := filepath.Join(dir, "capture.pcap")
	args := tcpdumpArgs(p, file)
	name := path
	if nice, err := exec.LookPath("nice"); err == nil {
		// A low priority: a capture must not take the computer's CPU from its work.
		name, args = nice, append([]string{"-n", "10", path}, args...)
	}
	// The process ends with SIGINT (stopProcess), not with a context, so that tcpdump flushes its file.
	cmd := exec.CommandContext(context.Background(), name, args...) //nolint:gosec // tcpdump with arguments the agent built and checked; the filter follows "--"
	var stderr lockedBuffer
	cmd.Stderr = &stderr
	setProcessGroup(cmd)
	if err := cmd.Start(); err != nil {
		return captured{}, fmt.Errorf("tcpdump did not start: %w", err)
	}
	exited := make(chan struct{})
	var waitErr error
	go func() { waitErr = cmd.Wait(); close(exited) }()
	sizeOf := func() int64 {
		if st, err := os.Stat(file); err == nil {
			return st.Size()
		}
		return 0
	}
	why := m.watch(ctx, p.CaptureID, p, sizeOf, exited)
	select {
	case <-exited:
		// It ended by itself: a bad interface or filter, or it was killed.
		if why == "exited" {
			msg := firstLine(stderr.String())
			if msg == "" && waitErr != nil {
				msg = waitErr.Error()
			}
			return captured{}, fmt.Errorf("tcpdump stopped: %s", msg)
		}
	default:
		stopProcess(cmd, exited, m.grace())
	}
	<-exited
	out := captured{file: file, ended: why}
	if mm := capturedLine.FindStringSubmatch(stderr.String()); mm != nil {
		out.packets, _ = strconv.ParseInt(mm[1], 10, 64)
	}
	return out, nil
}

func (m *Manager) grace() time.Duration {
	if m.StopGrace > 0 {
		return m.StopGrace
	}
	return 5 * time.Second
}

func firstLine(s string) string {
	for _, l := range bytes.Split([]byte(s), []byte("\n")) {
		if t := string(bytes.TrimSpace(l)); t != "" {
			return t
		}
	}
	return ""
}

// lockedBuffer is a buffer a process writes to while the agent reads it.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.b.Len() > 64<<10 {
		return len(p), nil
	}
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}
