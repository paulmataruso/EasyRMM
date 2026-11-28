package jobs

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Private packages (ADR-0092): a native job named agentproto.NativePrivateInstall
// downloads an installer the server holds, checks its SHA-256 against the
// signed params, and runs the platform's installer.

// PackageSource downloads private packages; *client.Client does.
type PackageSource interface {
	// Package writes the package with catalog id to w.
	Package(ctx context.Context, id string, w io.Writer) error
}

// WithPrivateInstall wraps an executor so that a private-package job installs
// the package and everything else runs as before.
func WithPrivateInstall(next func(context.Context, agentproto.JobPayload, string) agentproto.ResultRequest, src PackageSource) func(context.Context, agentproto.JobPayload, string) agentproto.ResultRequest {
	return func(ctx context.Context, p agentproto.JobPayload, workRoot string) agentproto.ResultRequest {
		if p.Shell != agentproto.ShellNative || p.Script != agentproto.NativePrivateInstall {
			return next(ctx, p, workRoot)
		}
		return privateInstall(ctx, p, workRoot, src)
	}
}

// installRun is what the installer's process did.
type installRun struct {
	code           int
	stdout, stderr string
	err            error
}

// runInstaller starts the installer; tests replace it.
var runInstaller = func(ctx context.Context, prog string, args []string, env []string) installRun {
	cmd := exec.CommandContext(ctx, prog, args...) //nolint:gosec,noctx // a fixed installer program with the downloaded file as its argument; CommandContext stops it
	cmd.Env = append(os.Environ(), env...)
	out, errOut := newCapture(), newCapture()
	cmd.Stdout, cmd.Stderr = out, errOut
	cmd.WaitDelay = 5 * time.Second
	err := cmd.Run()
	run := installRun{err: err}
	run.stdout, _ = out.Text()
	run.stderr, _ = errOut.Text()
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		run.code = exitErr.ExitCode()
	}
	return run
}

// parsePrivateParams checks the signed params of a private install.
func parsePrivateParams(raw []byte, goos string) (agentproto.PrivateInstallParams, error) {
	var in agentproto.PrivateInstallParams
	if err := json.Unmarshal(raw, &in); err != nil {
		return in, errors.New("the install parameters are not valid")
	}
	if _, err := uuid.Parse(in.PackageID); err != nil {
		return in, errors.New("the package id is not valid")
	}
	if b, err := hex.DecodeString(in.SHA256); err != nil || len(b) != sha256.Size {
		return in, errors.New("the package's SHA-256 is not valid")
	}
	if in.Size <= 0 || in.Size > agentproto.MaxPrivatePackage {
		return in, errors.New("the package's size is not valid")
	}
	switch in.Action {
	case "install", "upgrade", "uninstall":
	default:
		return in, fmt.Errorf("the action %q is not known", in.Action)
	}
	want := map[string]string{agentproto.PackageMSI: "windows", agentproto.PackageEXE: "windows",
		agentproto.PackageDEB: "linux", agentproto.PackageRPM: "linux"}[in.InstallerType]
	switch {
	case want == "":
		return in, fmt.Errorf("the installer type %q is not known", in.InstallerType)
	case want != goos:
		return in, fmt.Errorf("a .%s package does not run on %s", in.InstallerType, goos)
	case in.Action == "uninstall" && in.InstallerType == agentproto.PackageEXE:
		return in, errors.New("an .exe package cannot be removed")
	case in.Action == "uninstall" && (in.InstallerType == agentproto.PackageDEB || in.InstallerType == agentproto.PackageRPM) &&
		(in.Name == "" || strings.HasPrefix(in.Name, "-") || strings.ContainsAny(in.Name, " \t\r\n")):
		return in, errors.New("the package's name is not valid for removal")
	}
	return in, nil
}

// installCommand is the program and arguments that install or remove path,
// and the environment they run in. Windows tools are named by full path.
func installCommand(in agentproto.PrivateInstallParams, path, goos, sysRoot string) (prog string, args, env []string) {
	system := func(name string) string {
		if goos == "windows" && sysRoot != "" {
			return filepath.Join(sysRoot, "System32", name)
		}
		return name
	}
	switch in.InstallerType {
	case agentproto.PackageMSI:
		if in.Action == "uninstall" {
			return system("msiexec.exe"), []string{"/x", path, "/qn", "/norestart"}, nil
		}
		return system("msiexec.exe"), []string{"/i", path, "/qn", "/norestart"}, nil
	case agentproto.PackageEXE:
		return path, []string{"/S"}, nil
	case agentproto.PackageDEB:
		env = []string{"DEBIAN_FRONTEND=noninteractive"}
		if in.Action == "uninstall" {
			return "dpkg", []string{"-r", in.Name}, env
		}
		return "dpkg", []string{"--force-confold", "-i", path}, env
	default: // rpm
		switch in.Action {
		case "uninstall":
			return "rpm", []string{"-e", in.Name}, nil
		case "upgrade":
			return "rpm", []string{"-U", path}, nil
		}
		return "rpm", []string{"-i", path}, nil
	}
}

// successCode says whether an installer's exit code means it worked.
// msiexec's 3010 and 1641 are success with a restart pending.
func successCode(installerType string, code int) (ok bool, note string) {
	if code == 0 {
		return true, ""
	}
	if installerType == agentproto.PackageMSI && (code == 3010 || code == 1641) {
		return true, "Installed; a restart is needed to finish."
	}
	return false, ""
}

// download fetches the package into dir and checks its size and hash.
func download(ctx context.Context, src PackageSource, in agentproto.PrivateInstallParams, dir string) (string, error) {
	path := filepath.Join(dir, "package."+in.InstallerType)
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o700) //nolint:gosec // in the run's private folder
	if err != nil {
		return "", err
	}
	h := sha256.New()
	// One byte more than the size, so that a longer file is seen as one.
	err = src.Package(ctx, in.PackageID, io.MultiWriter(&limitWriter{w: f, left: in.Size + 1}, h))
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return "", fmt.Errorf("downloading the package failed: %w", err)
	}
	if st, err := os.Stat(path); err != nil || st.Size() != in.Size {
		return "", errors.New("the downloaded package is not the size the job names")
	}
	if got := hex.EncodeToString(h.Sum(nil)); got != in.SHA256 {
		return "", fmt.Errorf("the downloaded package's SHA-256 is %s, not %s; it was not installed", got, in.SHA256)
	}
	return path, nil
}

// limitWriter stops accepting after left bytes, so that a server that sends
// more than it said cannot fill the disk.
type limitWriter struct {
	w    io.Writer
	left int64
}

func (l *limitWriter) Write(b []byte) (int, error) {
	if int64(len(b)) > l.left {
		return 0, errors.New("the package is larger than the job names")
	}
	l.left -= int64(len(b))
	return l.w.Write(b)
}

func privateInstall(ctx context.Context, p agentproto.JobPayload, workRoot string, src PackageSource) agentproto.ResultRequest {
	res := agentproto.ResultRequest{StartedAt: time.Now().UTC(), AgentVersion: AgentVersion}
	fail := func(msg string) agentproto.ResultRequest {
		res.Status, res.Error, res.FinishedAt = agentproto.RunFailed, msg, time.Now().UTC()
		return res
	}
	in, err := parsePrivateParams(p.Params, runtime.GOOS)
	if err != nil {
		return fail(sentence(err.Error()))
	}
	if err := os.MkdirAll(workRoot, 0o700); err != nil {
		return fail("Could not prepare a working directory: " + err.Error())
	}
	dir, err := os.MkdirTemp(workRoot, "run-")
	if err != nil {
		return fail("Could not prepare a working directory: " + err.Error())
	}
	defer func() { _ = os.RemoveAll(dir) }()
	ctx, cancel := context.WithTimeout(ctx, time.Duration(p.TimeoutSeconds)*time.Second)
	defer cancel()
	path := ""
	// An uninstall by name needs no file; by .msi it needs the file, which
	// names the product.
	if !(in.Action == "uninstall" && (in.InstallerType == agentproto.PackageDEB || in.InstallerType == agentproto.PackageRPM)) {
		if path, err = download(ctx, src, in, dir); err != nil {
			if ctx.Err() != nil {
				return stopped(res, ctx, p.TimeoutSeconds)
			}
			return fail(sentence(err.Error()))
		}
	}
	prog, args, env := installCommand(in, path, runtime.GOOS, systemRootDir())
	run := runInstaller(ctx, prog, args, env)
	res.FinishedAt = time.Now().UTC()
	res.Stdout = run.stdout
	res.Stderr = run.stderr
	if ctx.Err() != nil {
		return stopped(res, ctx, p.TimeoutSeconds)
	}
	code := run.code
	res.ExitCode = &code
	ok, note := successCode(in.InstallerType, code)
	switch {
	case run.err == nil || ok:
		res.Status = agentproto.RunSucceeded
		if note != "" {
			res.Stdout += note + "\n"
		}
	case code != 0:
		res.Status, res.Error = agentproto.RunFailed, fmt.Sprintf("The installer exited with code %d.", code)
	default:
		res.Status, res.Error = agentproto.RunFailed, "Could not run the installer: "+run.err.Error()
	}
	return res
}

// stopped finishes a run the timeout or a cancel cut short.
func stopped(res agentproto.ResultRequest, ctx context.Context, seconds int) agentproto.ResultRequest {
	res.FinishedAt = time.Now().UTC()
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		res.Status = agentproto.RunTimedOut
		res.Error = fmt.Sprintf("Stopped after the %s timeout.", time.Duration(seconds)*time.Second)
	} else {
		res.Status, res.Error = agentproto.RunCanceled, "Stopped on request."
	}
	return res
}

// systemRootDir is the Windows directory, empty elsewhere.
func systemRootDir() string {
	if runtime.GOOS != "windows" {
		return ""
	}
	if d := os.Getenv("SystemRoot"); d != "" {
		return d
	}
	return `C:\Windows`
}
