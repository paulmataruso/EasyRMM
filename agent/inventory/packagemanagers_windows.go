//go:build windows

package inventory

import (
	"os"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// packageManagers reports winget and Chocolatey (ADR-0112).
func (c Collector) packageManagers() *agentproto.PackageManagers {
	var f managerFolders
	f.ProgramData, _ = windows.KnownFolderPath(windows.FOLDERID_ProgramData, 0)
	f.ProgramFiles, _ = windows.KnownFolderPath(windows.FOLDERID_ProgramFiles, 0)
	f.ChocolateyInstall = os.Getenv("ChocolateyInstall")
	if f.ProgramData == "" || f.ProgramFiles == "" {
		return nil
	}
	return readPackageManagers(f)
}
