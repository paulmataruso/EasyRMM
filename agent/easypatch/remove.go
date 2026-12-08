package easypatch

import (
	"context"
	"log/slog"
	"regexp"
	"strings"
)

// Removing the EasyPatch agent with the EasyRMM agent. An install of one is an install of both (the agent installs the EasyPatch agent
// itself), so a removal of one is a removal of both: before rc.35 the uninstall took the EasyRMM agent and MeshAgent and left the
// EasyPatch agent's service and files, so a new install of the same computer found a half-installed one.

// Remover is the platform's side of a removal; a System that is also a Remover is used. Remove takes the installed EasyPatch agent off
// the device and answers nil when there is none.
type Remover interface {
	Remove(ctx context.Context) error
}

// Remove removes the EasyPatch agent from this device. A failure is returned for the caller to log: the removal of the EasyRMM agent goes
// on whatever this says.
func Remove(ctx context.Context, log *slog.Logger) error {
	r, ok := platform().(Remover)
	if !ok {
		return nil
	}
	if log != nil {
		log.Info("removing the EasyPatch agent")
	}
	return r.Remove(ctx)
}

// uninstallEntry is one entry of Windows Installer's list of installed programs.
type uninstallEntry struct{ Key, DisplayName string }

var productCode = regexp.MustCompile(`^\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}$`)

// productCodes are the Windows Installer product codes of the EasyPatch agent among entries: an entry whose key is a product code and
// whose name is the agent's. Nothing else is ever uninstalled.
func productCodes(entries []uninstallEntry) []string {
	var out []string
	for _, e := range entries {
		if !productCode.MatchString(e.Key) {
			continue
		}
		if strings.EqualFold(strings.TrimSpace(e.DisplayName), "EasyPatch Agent") {
			out = append(out, e.Key)
		}
	}
	return out
}

// packageOwner reads the package that owns a file from the output of dpkg -S ("name: /path", maybe "name:arch: /path") or rpm -qf
// ("name-version-release.arch"), "" when the output is not that.
func packageOwner(tool, out string) string {
	line := strings.TrimSpace(strings.SplitN(strings.TrimSpace(out), "\n", 2)[0])
	if line == "" || strings.Contains(line, "not owned") || strings.Contains(line, "no path found") || strings.Contains(line, " ") && tool == "rpm" {
		return ""
	}
	if tool == "dpkg" {
		name, _, ok := strings.Cut(line, ": ")
		if !ok {
			return ""
		}
		name, _, _ = strings.Cut(name, ":")
		if !regexp.MustCompile(`^[a-z0-9][a-z0-9+.\-]*$`).MatchString(name) {
			return ""
		}
		return name
	}
	if !regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9+._\-:~^]*$`).MatchString(line) {
		return ""
	}
	return line
}
