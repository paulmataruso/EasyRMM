package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/host"
	"github.com/paulmataruso/easyrmm/agent/logcollect"
	"github.com/paulmataruso/easyrmm/agent/logconfig"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// fakeServices is a Windows service manager that remembers what it was asked.
type fakeServices struct {
	state      string
	installed  []host.Service
	calls      []string
	installErr error
}

func (f *fakeServices) Install(_ context.Context, s host.Service) error {
	if f.installErr != nil {
		return f.installErr
	}
	f.installed = append(f.installed, s)
	f.calls = append(f.calls, "install "+s.Name)
	f.state = "running"
	return nil
}

func (f *fakeServices) Restart(_ context.Context, n string) error {
	f.calls = append(f.calls, "restart "+n)
	return nil
}
func (f *fakeServices) Stop(_ context.Context, n string) error {
	f.calls = append(f.calls, "stop "+n)
	return nil
}
func (f *fakeServices) Remove(_ context.Context, n string) error {
	f.calls = append(f.calls, "remove "+n)
	f.state = "not installed"
	return nil
}
func (f *fakeServices) State(context.Context, string) string {
	if f.state == "" {
		return "not installed"
	}
	return f.state
}

const securityACL = "O:BAG:SYD:(A;;0xf0007;;;SY)(A;;0x7;;;BA)(A;;0x1;;;S-1-5-32-573)"

// winRunner answers wevtutil for a computer with only a Security log, and
// remembers the lists it was told to set.
func winRunner(acl *string, sets *int) logconfig.Runner {
	return func(_ context.Context, name string, args ...string) (string, error) {
		switch {
		case name == "wevtutil" && args[0] == "gl" && args[1] == "Security":
			return "name: Security\nchannelAccess: " + *acl + "\n", nil
		case name == "wevtutil" && args[0] == "sl":
			*acl = strings.TrimPrefix(args[2], "/ca:")
			*sets++
			return "", nil
		}
		return "", errors.New("not here")
	}
}

type winHarness struct {
	e        *env
	sd       *fakeServices
	wc       *windowsCollector
	acl      string
	sets     int
	protects []string
	programs []string // the program folder's readers, one entry per call
	dir      string
	logs     *bytes.Buffer
}

func newWinHarness(t *testing.T) *winHarness {
	t.Helper()
	root := t.TempDir()
	h := &winHarness{sd: &fakeServices{}, acl: securityACL, logs: &bytes.Buffer{}}
	p := host.Paths{Root: root, OS: "windows"}
	h.e = &env{paths: p, log: slog.New(slog.NewTextHandler(h.logs, nil)), sd: h.sd, isRoot: func() bool { return true }}
	h.dir = h.e.collectDir()
	h.wc = &windowsCollector{
		protect: func(dir, sid string) error {
			h.protects = append(h.protects, dir+"|"+sid)
			return os.MkdirAll(dir, 0o700)
		},
		program: func(dir string, readers ...string) error {
			h.programs = append(h.programs, strings.Join(readers, ","))
			return nil
		},
		run: winRunner(&h.acl, &h.sets),
	}
	return h
}

func TestWindowsCollectorIsInstalledWithItsAccountSpoolAndReadAccess(t *testing.T) {
	h := newWinHarness(t)
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	if len(h.sd.installed) != 1 {
		t.Fatalf("installed %d services: %v", len(h.sd.installed), h.logs)
	}
	s := h.sd.installed[0]
	if s.Name != "easyrmm-collect" || s.Account != `NT SERVICE\easyrmm-collect` || s.Binary != h.e.paths.Binary() {
		t.Errorf("service: %+v", s)
	}
	if got := strings.Join(s.Args, " "); got != "collect --windows-service --spool "+h.dir {
		t.Errorf("arguments: %s", got)
	}
	if len(h.protects) != 1 || h.protects[0] != h.dir+"|"+logconfig.CollectorSID() {
		t.Errorf("spool: %v", h.protects)
	}
	if !strings.Contains(h.acl, "(A;;0x1;;;"+logconfig.CollectorSID()+")") || h.sets != 1 {
		t.Errorf("Security's list: %s (%d writes)", h.acl, h.sets)
	}
	if !h.wc.synced {
		t.Error("not synced after a good install")
	}
}

func TestWindowsCollectorGetsReadAndExecuteOnTheProgramAndLosesItWhenRemoved(t *testing.T) {
	h := newWinHarness(t)
	ctx := context.Background()
	h.wc.ensure(ctx, h.e, false, h.dir)
	if len(h.programs) != 1 || h.programs[0] != logconfig.CollectorSID() {
		t.Fatalf("the program folder was given to %v", h.programs)
	}
	// Protecting the program folder again (an update, a repair) keeps the
	// entry while the service is installed, and drops it once it is not.
	if got := h.e.programReaders(ctx); len(got) != 1 || got[0] != logconfig.CollectorSID() {
		t.Errorf("readers with the service installed: %v", got)
	}
	if err := os.MkdirAll(filepath.Dir(h.e.paths.Binary()), 0o755); err != nil {
		t.Fatal(err)
	}
	h.wc.off(ctx, h.e, h.dir)
	if len(h.programs) != 2 || h.programs[1] != "" {
		t.Errorf("after removing, the program folder's readers: %v", h.programs)
	}
	if got := h.e.programReaders(ctx); len(got) != 0 {
		t.Errorf("readers with no service: %v", got)
	}
}

func TestWindowsCollectorNotStartedWhenTheProgramCannotBeOpenedToIt(t *testing.T) {
	h := newWinHarness(t)
	h.wc.program = func(string, ...string) error { return errors.New("denied") }
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	if len(h.sd.installed) != 0 || h.wc.synced {
		t.Errorf("installed %d, synced %v", len(h.sd.installed), h.wc.synced)
	}
}

func TestWindowsCollectorLeavesAccessToConfigureLoggingWhereItIsOn(t *testing.T) {
	h := newWinHarness(t)
	h.wc.ensure(context.Background(), h.e, true, h.dir)
	if h.sets != 0 || len(h.sd.installed) != 1 {
		t.Errorf("writes %d, installs %d", h.sets, len(h.sd.installed))
	}
}

func TestWindowsCollectorRunsThisAgentsBuildAndIsLeftAloneWhileRunning(t *testing.T) {
	h := newWinHarness(t)
	h.sd.state = "running" // left by the agent before an update
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	if got := strings.Join(h.sd.calls, ","); got != "install easyrmm-collect,restart easyrmm-collect" {
		t.Fatalf("after the agent starts: %s", got)
	}
	h.sd.calls = nil
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	if len(h.sd.calls) != 0 {
		t.Errorf("a running, synced service was touched: %v", h.sd.calls)
	}
	// Stopped by someone: started again at the next look.
	h.sd.state = "stopped"
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	if got := strings.Join(h.sd.calls, ","); got != "install easyrmm-collect" {
		t.Errorf("a stopped service: %s", got)
	}
	// An hour on, the configuration is put right again, with no restart.
	h.sd.calls = nil
	h.wc.syncedAt = time.Now().Add(-2 * collectorResync)
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	if got := strings.Join(h.sd.calls, ","); got != "install easyrmm-collect" {
		t.Errorf("the hourly look: %s", got)
	}
}

func TestWindowsCollectorFailureIsSaidOnceAndRetried(t *testing.T) {
	h := newWinHarness(t)
	h.sd.installErr = errors.New("access denied")
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	if n := strings.Count(h.logs.String(), "could not be started"); n != 1 {
		t.Errorf("said %d times: %s", n, h.logs)
	}
	if h.wc.synced {
		t.Error("synced after a failure")
	}
	h.sd.installErr = nil
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	if !h.wc.synced || !strings.Contains(h.logs.String(), "installed and running") {
		t.Errorf("not retried: %s", h.logs)
	}
}

func TestWindowsCollectorIsRemovedWhenOffWithItsSpoolAndAccess(t *testing.T) {
	h := newWinHarness(t)
	ctx := context.Background()
	h.wc.ensure(ctx, h.e, false, h.dir)
	if err := os.WriteFile(filepath.Join(h.dir, "1.blk"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	h.sd.calls = nil
	h.wc.off(ctx, h.e, h.dir)
	if got := strings.Join(h.sd.calls, ","); got != "remove easyrmm-collect" {
		t.Errorf("calls: %s", got)
	}
	if _, err := os.Stat(h.dir); !os.IsNotExist(err) {
		t.Error("the spool was not deleted")
	}
	if h.acl != securityACL {
		t.Errorf("Security's list was not put back: %s", h.acl)
	}
	// Looked at again a minute later, a removed collector is left alone.
	h.sd.calls = nil
	h.wc.off(ctx, h.e, h.dir)
	if len(h.sd.calls) != 0 {
		t.Errorf("a removed service was touched: %v", h.sd.calls)
	}
}

func TestUninstallRemovesTheWindowsCollector(t *testing.T) {
	h := newWinHarness(t)
	h.wc.ensure(context.Background(), h.e, false, h.dir)
	h.e.removeWindowsCollector(context.Background())
	if h.sd.State(context.Background(), "") != "not installed" {
		t.Error("the service is still there")
	}
	if _, err := os.Stat(h.dir); !os.IsNotExist(err) {
		t.Error("the spool is still there")
	}
	// Another system: nothing to do.
	lin := newHarness(t)
	lin.e.removeWindowsCollector(context.Background())
	if len(lin.calls) != 0 {
		t.Errorf("Linux ran: %v", lin.calls)
	}
}

func TestServiceHealthIsAFailedReaderUntilTheServiceRuns(t *testing.T) {
	cs := &logcollect.Status{Readers: []agentproto.ReaderStatus{{Reader: "winevent:Security", Failures: 2}}}
	if got := withServiceHealth(cs, true, "running"); got != cs {
		t.Error("a running service changed the status")
	}
	if got := withServiceHealth(cs, false, "stopped"); got != cs {
		t.Error("a computer with no service changed the status")
	}
	got := withServiceHealth(cs, true, "stopped")
	if len(got.Readers) != 2 || got.Readers[1].Reader != "service:easyrmm-collect" || got.Readers[1].Failures != 1 {
		t.Errorf("readers: %+v", got.Readers)
	}
	if len(cs.Readers) != 1 {
		t.Error("the collector's own status was changed")
	}
}

func TestCollectAsAServiceNeedsASpoolAndWritesItsLogThere(t *testing.T) {
	h := newHarness(t)
	if err := h.e.collect(context.Background(), []string{"--windows-service"}); err == nil {
		t.Error("a service without a spool")
	}
	dir := filepath.Join(t.TempDir(), "Collect")
	// Off Windows there is no service host: the command says so, and has made
	// its log.
	err := h.e.collect(context.Background(), []string{"--windows-service", "--spool", dir})
	if err == nil {
		t.Error("the Windows service host ran elsewhere")
	}
	if _, serr := os.Stat(filepath.Join(dir, logcollect.LogFile)); serr != nil {
		t.Errorf("no log: %v", serr)
	}
}

func TestCollectDirFollowsTheAgentsStateFolder(t *testing.T) {
	p := host.Paths{Root: t.TempDir(), OS: "windows"}
	e := &env{paths: p, log: slog.New(slog.NewTextHandler(io.Discard, nil))}
	if got, want := e.collectDir(), filepath.Join(filepath.Dir(p.State()), "Collect"); got != want {
		t.Errorf("%s, want %s", got, want)
	}
	if logconfig.CollectorService != host.CollectorWindowsService {
		t.Error("the access lists and the service name two collectors")
	}
}
