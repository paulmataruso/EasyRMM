package agentproto

import (
	"regexp"
	"strconv"
)

// Private software packages (ADR-0092, ADR-0119): an installer an operator uploaded to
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
	PackageMSI  = "msi"
	PackageMSIX = "msix"
	PackageEXE  = "exe"
	PackageDEB  = "deb"
	PackageRPM  = "rpm"
)

// CapPrivateInstallV2 is an agent that reads InstallArgs, UninstallCommand and
// Detect and installs .msix (ADR-0119). A build without it would ignore them,
// so a job that uses any of them is only sent to an agent that lists it.
const CapPrivateInstallV2 = "software.private.v2"

// Kinds of DetectionRule. Program, the default, is the program name in the
// device's inventory and is decided by the server; the others are decided by
// the agent in the job.
const (
	DetectProgram  = "program"
	DetectFile     = "file"
	DetectRegistry = "registry"
	// DetectMSIX is an .msix package's identity name among the provisioned
	// packages. The inventory does not list those.
	DetectMSIX = "msix"
)

// DetectionRule is how to tell whether a private package is installed: for
// DetectFile an absolute path, for DetectRegistry a key under HKLM, for
// DetectMSIX the package's identity name.
type DetectionRule struct {
	Kind  string `json:"kind"`
	Value string `json:"value"`
}

// PathSoftwarePackage is where an agent downloads a private package by its
// catalog id. The server serves it only to a device of the package's
// organization that has an unfinished run installing it. offset resumes a
// download that broke, from that byte.
func PathSoftwarePackage(id string, offset int64) string {
	p := "/api/agent/v1/software/packages/" + id
	if offset > 0 {
		p += "?offset=" + strconv.FormatInt(offset, 10)
	}
	return p
}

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
	// InstallArgs is put on the command line of an .msi or .exe exactly as
	// written (no shell reads it).
	InstallArgs string `json:"installArgs,omitempty"`
	// UninstallCommand removes an .exe package: the full path of a program on
	// the device and its arguments.
	UninstallCommand string `json:"uninstallCommand,omitempty"`
	// Detect is a device-side detection rule; nil leaves "installed?" to the
	// server.
	Detect *DetectionRule `json:"detect,omitempty"`
}

// Windows programs named by full path, quoted or not; an unquoted one has no
// space. The arguments after it are free text.
var windowsCommand = regexp.MustCompile(`^(?:"([A-Za-z]:\\[^"\x00-\x1f]+\.(?i:exe))"|([A-Za-z]:\\[^"\s\x00-\x1f]+\.(?i:exe)))(?: [^\x00-\x1f]*)?$`)

// MaxInstallText bounds InstallArgs and UninstallCommand.
const MaxInstallText = 1000

// CommandProgram returns the program a PrivateInstallParams.UninstallCommand
// runs, and whether the command is one: the full path of an .exe (in quotes
// when it holds a space), then its arguments.
func CommandProgram(command string) (string, bool) {
	m := windowsCommand.FindStringSubmatch(command)
	if m == nil || len(command) > MaxInstallText {
		return "", false
	}
	return m[1] + m[2], true
}
