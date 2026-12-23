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

// Private packages (ADR-0092, ADR-0119): a native job named agentproto.NativePrivateInstall
// downloads an installer the server holds, checks its SHA-256 against the
// signed params, and runs the platform's installer.

// PackageSource downloads private packages; *client.Client does.
type PackageSource interface {
	// Package writes the package with catalog id to w, from the byte offset.
	Package(ctx context.Context, id string, offset int64, w io.Writer) error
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

// launch is one program the handler runs.
type launch struct {
	prog string
	args []string
	// line, when set, is the whole Windows command line, used as written
	// instead of args: an installer's arguments are passed exactly as the
	// operator typed them (CreateProcess, no shell).
	line string
	env  []string
}

// installRun is what the installer's process did.
type installRun struct {
	code           int
	stdout, stderr string
	err            error
}

// runInstaller starts the installer; tests replace it.
var runInstaller = func(ctx context.Context, c launch) installRun {
	cmd := exec.CommandContext(ctx, c.prog, c.args...) //nolint:gosec,noctx // an installer the operator uploaded or named in the signed job; CommandContext stops it
	setCommandLine(cmd, c.line)
	cmd.Env = append(os.Environ(), c.env...)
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

// typePlatforms is where each installer type runs.
var typePlatforms = map[string]string{
	agentproto.PackageMSI: "windows", agentproto.PackageMSIX: "windows", agentproto.PackageEXE: "windows",
	agentproto.PackageDEB: "linux", agentproto.PackageRPM: "linux",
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
	want := typePlatforms[in.InstallerType]
	switch {
	case want == "":
		return in, fmt.Errorf("the installer type %q is not known", in.InstallerType)
	case want != goos:
		return in, fmt.Errorf("a .%s package does not run on %s", in.InstallerType, goos)
	case in.InstallArgs != "" && in.InstallerType != agentproto.PackageEXE && in.InstallerType != agentproto.PackageMSI:
		return in, fmt.Errorf("a .%s package takes no arguments", in.InstallerType)
	case len(in.InstallArgs) > agentproto.MaxInstallText || strings.ContainsAny(in.InstallArgs, "\r\n\x00"):
		return in, errors.New("the installer's arguments are not valid")
	case in.Action == "uninstall" && in.InstallerType == agentproto.PackageEXE && in.UninstallCommand == "":
		return in, errors.New("this .exe package has no uninstall command")
	case in.Action == "uninstall" && (in.InstallerType == agentproto.PackageDEB || in.InstallerType == agentproto.PackageRPM) &&
		(in.Name == "" || strings.HasPrefix(in.Name, "-") || strings.ContainsAny(in.Name, " \t\r\n")):
		return in, errors.New("the package's name is not valid for removal")
	}
	if in.UninstallCommand != "" {
		if _, ok := agentproto.CommandProgram(in.UninstallCommand); !ok || in.InstallerType != agentproto.PackageEXE {
			return in, errors.New("the uninstall command is not valid")
		}
	}
	return in, checkDetect(in)
}

// checkDetect holds a device-side detection rule to what can be checked here.
func checkDetect(in agentproto.PrivateInstallParams) error {
	msix := in.InstallerType == agentproto.PackageMSIX
	d := in.Detect
	if d == nil {
		if msix {
			return errors.New("an .msix package needs its identity name")
		}
		return nil
	}
	ok := d.Value != "" && !strings.ContainsAny(d.Value, "\r\n\x00")
	switch d.Kind {
	case agentproto.DetectFile:
		ok = ok && !msix && filepath.IsAbs(d.Value)
	case agentproto.DetectRegistry:
		ok = ok && !msix && typePlatforms[in.InstallerType] == "windows" && strings.HasPrefix(d.Value, `HKLM\`)
	case agentproto.DetectMSIX:
		ok = ok && msix
	default:
		ok = false
	}
	if !ok {
		return errors.New("the detection rule is not valid")
	}
	return nil
}

// msixScript installs or removes an .msix for every user of the computer.
// The file and name come from the environment, never from the script text.
const (
	msixInstall = `$ErrorActionPreference = 'Stop'
Add-AppxProvisionedPackage -Online -PackagePath $env:EASYRMM_PKG -SkipLicense | Out-Null`
	msixRemove = `$ErrorActionPreference = 'Stop'
Get-AppxProvisionedPackage -Online | Where-Object DisplayName -EQ $env:EASYRMM_NAME | Remove-AppxProvisionedPackage -Online -AllUsers | Out-Null
Get-AppxPackage -AllUsers -Name $env:EASYRMM_NAME | Remove-AppxPackage -AllUsers`
	// msixPresent exits 0 when the package is provisioned and 3 when not.
	msixPresent = `$ErrorActionPreference = 'Stop'
if (Get-AppxProvisionedPackage -Online | Where-Object DisplayName -EQ $env:EASYRMM_NAME) { exit 0 }
exit 3`
)

// systemTool is a Windows program by full path; elsewhere the name.
func systemTool(sysRoot string, parts ...string) string {
	if sysRoot == "" {
		return parts[len(parts)-1]
	}
	return filepath.Join(append([]string{sysRoot, "System32"}, parts...)...)
}

func powershellCommand(sysRoot, script string, env ...string) launch {
	return launch{prog: systemTool(sysRoot, "WindowsPowerShell", "v1.0", "powershell.exe"),
		args: []string{"-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script}, env: env}
}

// installCommand is the program that installs or removes the package at
// path, and the environment it runs in. Windows tools are named by full path.
func installCommand(in agentproto.PrivateInstallParams, path, sysRoot string) launch {
	switch in.InstallerType {
	case agentproto.PackageMSI:
		verb := "/i"
		if in.Action == "uninstall" {
			verb = "/x"
		}
		c := launch{prog: systemTool(sysRoot, "msiexec.exe"), args: []string{verb, path, "/qn", "/norestart"}}
		if in.InstallArgs != "" {
			c.line = `"` + c.prog + `" ` + verb + ` "` + path + `" /qn /norestart ` + in.InstallArgs
		}
		return c
	case agentproto.PackageEXE:
		if in.Action == "uninstall" {
			prog, _ := agentproto.CommandProgram(in.UninstallCommand)
			return launch{prog: prog, line: in.UninstallCommand}
		}
		if in.InstallArgs != "" {
			return launch{prog: path, line: `"` + path + `" ` + in.InstallArgs}
		}
		return launch{prog: path, args: []string{"/S"}}
	case agentproto.PackageMSIX:
		if in.Action == "uninstall" {
			return powershellCommand(sysRoot, msixRemove, "EASYRMM_NAME="+in.Detect.Value)
		}
		return powershellCommand(sysRoot, msixInstall, "EASYRMM_PKG="+path)
	case agentproto.PackageDEB:
		env := []string{"DEBIAN_FRONTEND=noninteractive"}
		if in.Action == "uninstall" {
			return launch{prog: "dpkg", args: []string{"-r", in.Name}, env: env}
		}
		return launch{prog: "dpkg", args: []string{"--force-confold", "-i", path}, env: env}
	default: // rpm
		switch in.Action {
		case "uninstall":
			return launch{prog: "rpm", args: []string{"-e", in.Name}}
		case "upgrade":
			return launch{prog: "rpm", args: []string{"-U", path}}
		}
		return launch{prog: "rpm", args: []string{"-i", path}}
	}
}

// needsFile says whether the action runs the downloaded file: everything but
// a removal by name or by the package's own command. msiexec removes by the
// .msi file, which names the product.
func needsFile(in agentproto.PrivateInstallParams) bool {
	return in.Action != "uninstall" || in.InstallerType == agentproto.PackageMSI
}

// detected evaluates a device-side detection rule.
func detected(ctx context.Context, d agentproto.DetectionRule, sysRoot string) (bool, error) {
	switch d.Kind {
	case agentproto.DetectFile:
		_, err := os.Stat(d.Value)
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return err == nil, err
	case agentproto.DetectRegistry:
		return registryKeyExists(d.Value)
	default: // msix
		run := runInstaller(ctx, powershellCommand(sysRoot, msixPresent, "EASYRMM_NAME="+d.Value))
		switch {
		case run.err == nil:
			return true, nil
		case run.code == 3:
			return false, nil
		}
		return false, fmt.Errorf("listing the provisioned packages failed: %s", strings.TrimSpace(run.stderr))
	}
}

// successCode says whether an installer's exit code means it worked. The
// Windows Installer's 3010 and 1641 are success with a restart pending, and
// many .exe installers pass them on.
func successCode(installerType string, code int) (ok bool, note string) {
	if code == 0 {
		return true, ""
	}
	if typePlatforms[installerType] == "windows" && (code == 3010 || code == 1641) {
		return true, "A restart is needed to finish."
	}
	return false, ""
}

// Retries of a broken download, each resuming where the last one stopped.
var (
	downloadAttempts = 5
	downloadPause    = 5 * time.Second
)

// download fetches the package into dir, resuming a broken transfer, and
// checks its size and hash.
func download(ctx context.Context, src PackageSource, in agentproto.PrivateInstallParams, dir string) (string, error) {
	path := filepath.Join(dir, "package."+in.InstallerType)
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o700) //nolint:gosec // in the run's private folder
	if err != nil {
		return "", err
	}
	var have int64
	for attempt := 1; ; attempt++ {
		// One byte more than the size, so that a longer file is seen as one.
		w := &limitWriter{w: f, left: in.Size - have + 1}
		start := w.left
		err = src.Package(ctx, in.PackageID, have, w)
		have += start - w.left
		if err == nil || attempt >= downloadAttempts || have > in.Size || ctx.Err() != nil {
			break
		}
		select {
		case <-ctx.Done():
		case <-time.After(downloadPause):
		}
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return "", fmt.Errorf("downloading the package failed: %w", err)
	}
	if have != in.Size {
		return "", errors.New("the downloaded package is not the size the job names")
	}
	got, err := fileSHA256(path)
	if err != nil {
		return "", err
	}
	if got != in.SHA256 {
		return "", fmt.Errorf("the downloaded package's SHA-256 is %s, not %s; it was not installed", got, in.SHA256)
	}
	return path, nil
}

func fileSHA256(path string) (string, error) {
	f, err := os.Open(path) //nolint:gosec // the file just downloaded into the run's folder
	if err != nil {
		return "", err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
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
	n, err := l.w.Write(b)
	l.left -= int64(n)
	return n, err
}

// alreadyThere is what a run says when the device is already as asked, or
// empty when the installer must run.
func alreadyThere(action string, present bool) string {
	switch {
	case action == "install" && present:
		return "Already installed; nothing was run."
	case action == "upgrade" && !present:
		return "Not installed; there is nothing to update."
	case action == "uninstall" && !present:
		return "Not installed; nothing was run."
	}
	return ""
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
	sysRoot := systemRootDir()
	if in.Detect != nil {
		present, err := detected(ctx, *in.Detect, sysRoot)
		if ctx.Err() != nil {
			return stopped(res, ctx, p.TimeoutSeconds)
		}
		if err != nil {
			return fail("Could not check the detection rule: " + err.Error())
		}
		if msg := alreadyThere(in.Action, present); msg != "" {
			zero := 0
			res.Status, res.ExitCode, res.Stdout, res.FinishedAt = agentproto.RunSucceeded, &zero, msg+"\n", time.Now().UTC()
			return res
		}
	}
	path := ""
	if needsFile(in) {
		if path, err = download(ctx, src, in, dir); err != nil {
			if ctx.Err() != nil {
				return stopped(res, ctx, p.TimeoutSeconds)
			}
			return fail(sentence(err.Error()))
		}
	}
	run := runInstaller(ctx, installCommand(in, path, sysRoot))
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
	// A restart may be what makes the rule true, so it is not held to then.
	if res.Status == agentproto.RunSucceeded && note == "" && in.Detect != nil {
		present, err := detected(ctx, *in.Detect, sysRoot)
		switch {
		case err != nil:
			res.Status, res.Error = agentproto.RunFailed, "The installer finished, but the detection rule could not be checked: "+err.Error()
		case present == (in.Action == "uninstall"):
			res.Status = agentproto.RunFailed
			res.Error = "The installer finished, but the detection rule says the software is " +
				map[bool]string{true: "still installed.", false: "not installed."}[present]
		}
		res.FinishedAt = time.Now().UTC()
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
