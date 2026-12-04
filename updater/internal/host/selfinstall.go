package host

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

// The updater's files in a deployment bundle, under deploy/updater/: the
// program for each architecture, and its systemd units.
var unitFiles = []string{"easyrmm-updater.service", "easyrmm-updater.timer"}

func bundledBinary(deployDir string) string {
	return filepath.Join(deployDir, "updater", "easyrmm-updater-linux-"+runtime.GOARCH)
}

// Install is where the updater is installed: setup.sh puts it there, and
// a confirmed upgrade replaces it with the new bundle's.
type Install struct {
	Binary  string // /usr/local/sbin/easyrmm-updater
	UnitDir string // /etc/systemd/system
	// Systemctl runs systemctl; nil runs the real one.
	Systemctl func(ctx context.Context, args ...string) error
}

// DefaultInstall is where setup.sh installs the updater.
var DefaultInstall = Install{Binary: "/usr/local/sbin/easyrmm-updater", UnitDir: "/etc/systemd/system"}

func systemctl(ctx context.Context, args ...string) error {
	cmd := exec.CommandContext(ctx, "systemctl", args...) //nolint:gosec // arguments the updater builds
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C"}
	cmd.SysProcAttr = ownGroup()
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("systemctl %v: %w: %s", args, err, lastLines(string(out), 3))
	}
	return nil
}

// replaceFrom installs the updater and its units from a deploy/ directory
// the updater unpacked from a verified bundle, each renamed into place,
// and has systemd read the units again. The running updater carries on:
// the next run is the new one.
func (in Install) replaceFrom(ctx context.Context, deployDir string) error {
	files := map[string]string{bundledBinary(deployDir): in.Binary}
	for _, u := range unitFiles {
		files[filepath.Join(deployDir, "updater", u)] = filepath.Join(in.UnitDir, u)
	}
	for src, dst := range files {
		data, err := os.ReadFile(src) //nolint:gosec // from the verified bundle the updater unpacked, root's
		if err != nil {
			return fmt.Errorf("the bundle's updater: %w", err)
		}
		perm := os.FileMode(0o644)
		if dst == in.Binary {
			perm = 0o755
		}
		if err := writeFileAtomic(dst, data, perm); err != nil {
			return err
		}
	}
	if err := in.replaceRequestUnits(ctx, deployDir); err != nil {
		return err
	}
	if err := in.replaceWatchdogUnits(ctx, deployDir); err != nil {
		return err
	}
	run := in.Systemctl
	if run == nil {
		run = systemctl
	}
	return run(ctx, "daemon-reload")
}

// The units that carry out the console's requests (ADR-0057, "Amended
// 2026-12-03"). A bundle from before them has none, and an upgrade to one
// that has installs them; the path unit is a template whose @DATA_ROOT@ is
// the deployment's data root, as setup.sh puts it.
const (
	requestsServiceUnit = "easyrmm-updater-requests.service"
	requestsPathUnit    = "easyrmm-updater-requests.path"
)

// The host watchdog's units (ADR-0097). A bundle from before it has none, and
// an upgrade to one that has installs them and starts the timer.
const (
	watchdogServiceUnit = "easyrmm-watchdog.service"
	watchdogTimerUnit   = "easyrmm-watchdog.timer"
)

func (in Install) replaceWatchdogUnits(ctx context.Context, deployDir string) error {
	svc, err := os.ReadFile(filepath.Join(deployDir, "updater", watchdogServiceUnit)) //nolint:gosec // the verified bundle's, root's
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("the bundle's %s: %w", watchdogServiceUnit, err)
	}
	timer, err := os.ReadFile(filepath.Join(deployDir, "updater", watchdogTimerUnit)) //nolint:gosec // the verified bundle's, root's
	if err != nil {
		return fmt.Errorf("the bundle's %s: %w", watchdogTimerUnit, err)
	}
	if err := writeFileAtomic(filepath.Join(in.UnitDir, watchdogServiceUnit), svc, 0o644); err != nil {
		return err
	}
	if err := writeFileAtomic(filepath.Join(in.UnitDir, watchdogTimerUnit), timer, 0o644); err != nil {
		return err
	}
	run := in.Systemctl
	if run == nil {
		run = systemctl
	}
	if err := run(ctx, "daemon-reload"); err != nil {
		return err
	}
	return run(ctx, "enable", "--now", watchdogTimerUnit)
}

func (in Install) replaceRequestUnits(ctx context.Context, deployDir string) error {
	svc, err := os.ReadFile(filepath.Join(deployDir, "updater", requestsServiceUnit)) //nolint:gosec // the verified bundle's, root's
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("the bundle's %s: %w", requestsServiceUnit, err)
	}
	tmpl, err := os.ReadFile(filepath.Join(deployDir, "updater", requestsPathUnit)) //nolint:gosec // the verified bundle's, root's
	if err != nil {
		return fmt.Errorf("the bundle's %s: %w", requestsPathUnit, err)
	}
	env, err := readOwnFile(filepath.Join(deployDir, ".env"), maxEnvBytes)
	if err != nil {
		return fmt.Errorf("the deployment's .env: %w", err)
	}
	root := envValue(env, "EASYRMM_DATA_ROOT")
	if root == "" {
		root = "/srv/easyrmm"
	}
	if !dataRootRE.MatchString(root) || filepath.Clean(root) != root || root == "/" {
		return fmt.Errorf("the deployment's data root %q is not a clean absolute path", root)
	}
	path := strings.ReplaceAll(string(tmpl), "@DATA_ROOT@", root)
	if err := writeFileAtomic(filepath.Join(in.UnitDir, requestsServiceUnit), svc, 0o644); err != nil {
		return err
	}
	if err := writeFileAtomic(filepath.Join(in.UnitDir, requestsPathUnit), []byte(path), 0o644); err != nil {
		return err
	}
	run := in.Systemctl
	if run == nil {
		run = systemctl
	}
	if err := run(ctx, "daemon-reload"); err != nil {
		return err
	}
	return run(ctx, "enable", "--now", requestsPathUnit)
}
