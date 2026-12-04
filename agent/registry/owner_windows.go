//go:build windows

package registry

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/winpolicy"
)

// ownerTimeout is how long a prepare waits for the reader: a prepare has 30
// seconds in all.
const ownerTimeout = 20 * time.Second

// defaultOptions are the options of a run on this computer: the ownership
// reader as a child process of the agent, and Windows hardening's manifest.
func defaultOptions(version string) Options {
	return Options{AgentVersion: version, Owners: runOwnerReader, Manifest: readHardeningManifest}
}

// readHardeningManifest reads %ProgramData%\EasyRMM\Hardening\manifest.json,
// from Windows' known folder and not from an environment variable. The
// folder is made for SYSTEM and Administrators alone by the hardening script.
func readHardeningManifest() ([]byte, error) {
	dir, err := windows.KnownFolderPath(windows.FOLDERID_ProgramData, windows.KF_FLAG_DEFAULT)
	if err != nil {
		return nil, err
	}
	b, err := os.ReadFile(filepath.Join(dir, "EasyRMM", "Hardening", "manifest.json")) //nolint:gosec // a fixed path under ProgramData
	if err != nil {
		return nil, err
	}
	if len(b) > 8<<20 {
		return nil, errors.New("the manifest is larger than the agent reads")
	}
	return b, nil
}

type ownerRequestValue struct {
	Path     string `json:"path"`
	Name     string `json:"name"`
	Defender bool   `json:"defender,omitempty"`
}

// runOwnerReader starts ADR-0054's reader (winpolicy.Query) as Windows
// PowerShell 5.1, a child of the agent, with the values' paths in a request
// file in a folder of its own, and reads its one answer line. Where it cannot
// run (exit 3), cannot be started or takes too long, the note says so and the
// caller shows the owner as one that cannot be told.
func runOwnerReader(values []OwnerValue) ([]OwnerAnswer, string) {
	dir, err := os.MkdirTemp("", "easyrmm-owner-")
	if err != nil {
		return nil, "The ownership reader could not make a working folder: " + err.Error() + "."
	}
	defer os.RemoveAll(dir)
	script, request := filepath.Join(dir, "easyrmm-winpolicy.ps1"), filepath.Join(dir, "request.json")
	var req struct {
		Registry []ownerRequestValue `json:"registry"`
	}
	for _, v := range values {
		req.Registry = append(req.Registry, ownerRequestValue{Path: v.Path, Name: v.Name,
			Defender: strings.Contains(strings.ToLower(v.Path), "windows defender")})
	}
	body, err := json.Marshal(req)
	if err != nil {
		return nil, err.Error()
	}
	if err := os.WriteFile(script, []byte(winpolicy.Query()), 0o600); err != nil {
		return nil, "The ownership reader could not be written: " + err.Error() + "."
	}
	if err := os.WriteFile(request, body, 0o600); err != nil {
		return nil, "The ownership reader could not be asked: " + err.Error() + "."
	}
	sys, err := windows.GetSystemDirectory()
	if err != nil {
		return nil, "Windows' folder could not be found."
	}
	ps := filepath.Join(sys, "WindowsPowerShell", "v1.0", "powershell.exe")
	ctx, cancel := context.WithTimeout(context.Background(), ownerTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, ps, "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, request) //nolint:gosec // Windows PowerShell from System32, our own script and request
	var out, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &stderr
	err = cmd.Run()
	if ctx.Err() != nil {
		return nil, "The ownership reader took longer than the prepare may."
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) && exit.ExitCode() == 3 {
		return nil, "The ownership reader cannot run here: it needs an administrator, and PowerShell in full language mode."
	}
	if err != nil {
		return nil, "The ownership reader failed: " + strings.TrimSpace(fmt.Sprint(err)) + "."
	}
	return parseOwnerOutput(out.String(), len(values))
}

// parseOwnerOutput finds the reader's line in what it printed.
func parseOwnerOutput(out string, want int) ([]OwnerAnswer, string) {
	for _, line := range strings.Split(out, "\n") {
		rest, ok := strings.CutPrefix(strings.TrimSpace(line), winpolicy.QueryResultPrefix)
		if !ok {
			continue
		}
		var a struct {
			Registry []OwnerAnswer `json:"registry"`
		}
		if json.Unmarshal([]byte(rest), &a) != nil || len(a.Registry) != want {
			return nil, "The ownership reader's answer was not as asked."
		}
		return a.Registry, ""
	}
	return nil, "The ownership reader gave no answer."
}
