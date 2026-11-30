package agentproto

// Private software packages (ADR-0092): an installer an operator uploaded to
// the server. A job of shell ShellNative with the script NativePrivateInstall
// has the agent download the file from the server (a signed request, like
// every agent request), check its SHA-256 against the signed params, and run
// the platform's installer.

// NativePrivateInstall is the native handler's name.
const NativePrivateInstall = "software.private"

// MaxPrivatePackage is the largest private package, in bytes: 500 MB.
const MaxPrivatePackage = 500 << 20

// Installer types of a private package.
const (
	PackageMSI = "msi"
	PackageEXE = "exe"
	PackageDEB = "deb"
	PackageRPM = "rpm"
)

// PathSoftwarePackage is where an agent downloads a private package by its
// catalog id. The server serves it only to a device of the package's
// organization.
func PathSoftwarePackage(id string) string { return "/api/agent/v1/software/packages/" + id }

// PrivateInstallParams are the parameters of NativePrivateInstall. The job's
// signature covers them, so the agent trusts the hash.
type PrivateInstallParams struct {
	// Action is install, upgrade or uninstall.
	Action string `json:"action"`
	// PackageID is the catalog entry's id, which names the download.
	PackageID string `json:"packageId"`
	// Name is the package's name: the program's name for dpkg and RPM
	// removal.
	Name          string `json:"name"`
	Version       string `json:"version,omitempty"`
	InstallerType string `json:"installerType"`
	SHA256        string `json:"sha256"`
	Size          int64  `json:"size"`
}
