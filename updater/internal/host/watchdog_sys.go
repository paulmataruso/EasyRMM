package host

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// SystemWatchdog is the host's side of the watchdog: Docker, /proc, the
// disk and systemd.
type SystemWatchdog struct {
	Docker Docker
	// Project is the Compose project whose containers are looked at;
	// "easyrmm" unless a drill runs its own.
	Project string
	// ProbeFiles are files read back from the disk to see that it answers.
	ProbeFiles []string
	// MarkerPath is the file, on a filesystem that is memory, that says a
	// reboot was asked for in this boot.
	MarkerPath string
	// Reader of /proc, replaceable.
	ProcDir   string
	Systemctl func(ctx context.Context, args ...string) error
}

// NewSystemWatchdog is the watchdog's host side as setup.sh installs it.
func NewSystemWatchdog(d Docker) *SystemWatchdog {
	return &SystemWatchdog{
		Docker:     d,
		ProbeFiles: []string{"/usr/local/sbin/easyrmm-updater", "/etc/os-release", "/bin/sh"},
		MarkerPath: "/run/easyrmm-watchdog-rebooting",
		ProcDir:    "/proc",
		Systemctl:  systemctl,
	}
}

func (s *SystemWatchdog) project() string {
	if s.Project != "" {
		return s.Project
	}
	return Project
}

func isEROFS(err error) bool { return errors.Is(err, syscall.EROFS) }

// Containers lists the containers of the Compose project whose working
// directory is dir: another deployment's, and anything else on the host, is
// not the watchdog's to touch.
func (s *SystemWatchdog) Containers(ctx context.Context, dir string) ([]Container, error) {
	const format = `{{.Label "com.docker.compose.service"}}|{{.Label "com.docker.compose.project.working_dir"}}|{{.State}}|{{.Status}}`
	out, err := s.Docker.R.Run(ctx, "", nil, "ps", "-a", "--filter", "label=com.docker.compose.project="+s.project(), "--format", format)
	if err != nil {
		return nil, err
	}
	return parseContainers(string(out), dir), nil
}

func parseContainers(out, dir string) []Container {
	var cs []Container
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		f := strings.SplitN(strings.TrimSpace(line), "|", 4)
		if len(f) != 4 || f[0] == "" || filepath.Clean(f[1]) != filepath.Clean(dir) {
			continue
		}
		cs = append(cs, Container{Service: f[0], Running: f[2] == "running", Unhealthy: f[2] == "running" && strings.Contains(f[3], "(unhealthy)")})
	}
	return cs
}

// Restart runs `docker compose restart service` in the deployment.
func (s *SystemWatchdog) Restart(ctx context.Context, dir, service string) error {
	_, err := s.Docker.R.Run(ctx, dir, nil, "compose", "restart", service)
	return err
}

// Mounts reads /proc/self/mounts.
func (s *SystemWatchdog) Mounts() ([]Mount, error) {
	f, err := os.Open(filepath.Join(s.ProcDir, "self", "mounts"))
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return parseMounts(f)
}

func parseMounts(r io.Reader) ([]Mount, error) {
	var ms []Mount
	sc := bufio.NewScanner(r)
	for sc.Scan() {
		f := strings.Fields(sc.Text())
		if len(f) < 4 {
			continue
		}
		ms = append(ms, Mount{Point: f[1], Options: strings.Split(f[3], ",")})
	}
	return ms, sc.Err()
}

// WriteProbe writes a byte below dir, syncs it and removes it.
func (s *SystemWatchdog) WriteProbe(dir string) error {
	f, err := os.OpenFile(filepath.Join(dir, ".watchdog-probe"), os.O_WRONLY|os.O_CREATE|os.O_TRUNC|syscall.O_NOFOLLOW, 0o600) //nolint:gosec // a fixed name below the watchdog's own directory
	if err != nil {
		return err
	}
	_, werr := f.Write([]byte{1})
	if werr == nil {
		werr = f.Sync()
	}
	cerr := f.Close()
	rerr := os.Remove(f.Name())
	return errors.Join(werr, cerr, rerr)
}

// readTimeout bounds a read of the disk: a stalled disk blocks a read, and
// the watchdog must go on.
const readTimeout = 15 * time.Second

// ReadProbe reads each probe file from the disk, after telling the kernel to
// drop what it cached of it.
func (s *SystemWatchdog) ReadProbe(ctx context.Context) error {
	done := make(chan error, 1)
	go func() {
		var errs []error
		for _, p := range s.ProbeFiles {
			f, err := os.Open(p) //nolint:gosec // the watchdog's own list
			if err != nil {
				if errors.Is(err, os.ErrNotExist) {
					continue
				}
				errs = append(errs, err)
				continue
			}
			_ = unix.Fadvise(int(f.Fd()), 0, 0, unix.FADV_DONTNEED) //nolint:gosec // a descriptor number
			_, err = io.Copy(io.Discard, io.LimitReader(f, 1<<20))
			_ = f.Close()
			if err != nil {
				errs = append(errs, err)
			}
		}
		done <- errors.Join(errs...)
	}()
	select {
	case err := <-done:
		return err
	case <-time.After(readTimeout):
		return fmt.Errorf("a read took longer than %s", readTimeout)
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Uptime reads /proc/uptime.
func (s *SystemWatchdog) Uptime() (time.Duration, error) {
	b, err := os.ReadFile(filepath.Join(s.ProcDir, "uptime"))
	if err != nil {
		return 0, err
	}
	f := strings.Fields(string(b))
	if len(f) == 0 {
		return 0, errors.New("/proc/uptime is empty")
	}
	secs, err := strconv.ParseFloat(f[0], 64)
	return time.Duration(secs * float64(time.Second)), err
}

// BootID reads the kernel's ID of this boot.
func (s *SystemWatchdog) BootID() (string, error) {
	b, err := os.ReadFile(filepath.Join(s.ProcDir, "sys", "kernel", "random", "boot_id"))
	return strings.TrimSpace(string(b)), err
}

// MarkRebooting creates the marker; it is in /run, which a reboot empties.
func (s *SystemWatchdog) MarkRebooting() (bool, error) {
	f, err := os.OpenFile(s.MarkerPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600)
	if errors.Is(err, os.ErrExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, f.Close()
}

// Reboot runs systemctl reboot.
func (s *SystemWatchdog) Reboot(ctx context.Context) error {
	return s.Systemctl(ctx, "reboot")
}

// BootEvidence looks in the kernel's log of this boot for what ext4 says
// after a stop without unmounting: a journal recovery, an orphan cleanup.
func (s *SystemWatchdog) BootEvidence(ctx context.Context) string {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "dmesg", "--notime").Output() //nolint:gosec // fixed command
	if err != nil {
		return ""
	}
	return unclean(string(out))
}

// unclean picks the lines of a kernel log that show an unclean stop.
func unclean(log string) string {
	var found []string
	for _, line := range strings.Split(log, "\n") {
		l := strings.ToLower(line)
		if (strings.Contains(l, "ext4-fs") || strings.Contains(l, "xfs")) &&
			(strings.Contains(l, "recovery complete") || strings.Contains(l, "orphan") || strings.Contains(l, "recovering journal") || strings.Contains(l, "starting recovery")) {
			found = append(found, strings.TrimSpace(line))
		}
		if len(found) == 3 {
			break
		}
	}
	return shorten(strings.Join(found, " / "))
}

// Integrity runs pg_amcheck on every database of the main PostgreSQL, and
// asks it whether data checksums are on.
func (s *SystemWatchdog) Integrity(ctx context.Context, dir string) (IntegrityResult, error) {
	var res IntegrityResult
	out, err := s.Docker.Exec(ctx, dir, nil, "postgres", "postgres", "psql", "-X", "-q", "-A", "-t", "-p", "15432", "-d", "postgres", "-c", "SHOW data_checksums")
	if err != nil {
		return res, fmt.Errorf("PostgreSQL does not answer: %w", err)
	}
	res.Checksums = strings.TrimSpace(string(out))
	if res.Checksums != "on" && res.Checksums != "off" {
		res.Checksums = "unknown"
	}
	// --install-missing adds the amcheck extension where it is not; it
	// changes no data.
	out, err = s.Docker.Exec(ctx, dir, nil, "postgres", "postgres", "pg_amcheck", "-p", "15432", "--all", "--install-missing", "--jobs", "2")
	if err == nil {
		res.OK = true
		return res, nil
	}
	if ctx.Err() != nil {
		return res, ctx.Err()
	}
	// pg_amcheck exits 2 when it found a problem, 1 when it could not run;
	// docker compose exec passes the code on, and the Runner's error names it.
	if strings.Contains(err.Error(), "exit status 2") {
		res.Output = lastLines(string(out)+" "+err.Error(), 6)
		return res, nil
	}
	return res, err
}
