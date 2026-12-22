package jobs

import (
	"context"
	_ "embed" // the software action scripts
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Software actions (ADR-0028).
const (
	ActionInstall   = "install"
	ActionUpgrade   = "upgrade"
	ActionUninstall = "uninstall"
)

// Package managers. ManagerSystem is the Linux distribution's own: apt-get,
// dnf, yum or zypper, whichever the device has.
const (
	ManagerWinget     = "winget"
	ManagerChocolatey = "chocolatey"
	ManagerSystem     = "system"
	// ManagerPrivate is a package an operator uploaded to the server
	// (ADR-0092); the agent downloads and installs it itself.
	ManagerPrivate = "private"
	// ManagerOffice is Microsoft Office through the Office Deployment Tool
	// (ADR-0105); Windows only. Its request is Software.Office.
	ManagerOffice = "office"
)

// Kinds of job.
const (
	KindScript   = "script"
	KindSoftware = "software"
)

// DefaultSoftwareTimeout is how long a software action may run unless the
// request says otherwise: large installers take a while.
const DefaultSoftwareTimeout = 3600

var (
	//go:embed software/linux.sh
	linuxScript string
	//go:embed software/winget.ps1
	wingetScript string
	//go:embed software/chocolatey.ps1
	chocolateyScript string
	// officeBase installs Microsoft Office through the Office Deployment
	// Tool (ADR-0105); officeManage adds update, repair, change channel and
	// uninstall. officeScript joins them (software_office.go). The request is
	// one base64 argument.
	//go:embed software/office.ps1
	officeBase string
	//go:embed software/office-manage.ps1
	officeManage string
	//go:embed software/office-activate.ps1
	officeActivate string
	// adminOnlyScript defines Test-AdminOnly for the Windows scripts.
	//go:embed software/adminonly.ps1
	adminOnlyScript string
)

// manager is what EasyRMM knows of a package manager.
type manager struct {
	name     string // how people write it
	platform string
	shell    string
	script   string
	// pkg is what a package name may look like. Names never start with a
	// dash, so that one cannot be read as an option.
	pkg *regexp.Regexp
}

var managers = map[string]manager{
	ManagerWinget: {"winget", "windows", agentproto.ShellPowerShell, adminOnlyScript + wingetScript,
		regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$`)},
	ManagerChocolatey: {"Chocolatey", "windows", agentproto.ShellPowerShell, adminOnlyScript + chocolateyScript,
		regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$`)},
	ManagerSystem: {"the system's package manager", "linux", agentproto.ShellSh, linuxScript,
		regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._+:-]{0,127}$`)},
	// Office's package is its first product ID, or "Office".
	ManagerOffice: {"Microsoft Office", "windows", agentproto.ShellPowerShell, adminOnlyScript + officeScript,
		regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$`)},
}

var versionPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._+~:-]{0,63}$`)

// Software is the action a software job carries.
type Software struct {
	Action  string `json:"action"`
	Manager string `json:"manager"`
	Package string `json:"package"`
	// Version is for installs only; empty takes the newest.
	Version string `json:"version,omitempty"`
	// PackageID, SHA256, InstallerType and Size describe a private package
	// (ManagerPrivate) and are empty for every other manager. Package is
	// then the catalog identifier. They are checked against the catalog when
	// the job is created.
	PackageID     string `json:"packageId,omitempty"`
	SHA256        string `json:"sha256,omitempty"`
	InstallerType string `json:"installerType,omitempty"`
	Size          int64  `json:"size,omitempty"`
	// Office is the request of an Office job (ManagerOffice) and nil for
	// every other manager. A pointer, so Software stays comparable.
	Office *office.Request `json:"office,omitempty"`
}

// privatePackageName is what a private package's identifier may look like:
// the installed program's name, so spaces and parentheses are allowed.
var privatePackageName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._+:() -]{0,127}$`)

// ValidPrivateName reports whether name may identify a private package.
func ValidPrivateName(name string) bool { return privatePackageName.MatchString(name) }

// ValidVersion reports whether v is a version an install may be pinned to.
func ValidVersion(v string) bool { return versionPattern.MatchString(v) }

// PrivatePlatform is the platform an installer type runs on, empty for an
// unknown type.
func PrivatePlatform(installerType string) string {
	switch installerType {
	case agentproto.PackageMSI, agentproto.PackageMSIX, agentproto.PackageEXE:
		return "windows"
	case agentproto.PackageDEB, agentproto.PackageRPM:
		return "linux"
	}
	return ""
}

// label names the action for job lists: "Install jq",
// "Uninstall Mozilla.Firefox (winget)".
func (sw Software) label() string {
	if sw.Manager == ManagerOffice {
		if sw.Office != nil {
			if res, err := office.Validate(office.Action(sw.Action), *sw.Office, office.Env{}); err == nil {
				return res.Label()
			}
		}
		return "Office " + sw.Action
	}
	verb := map[string]string{ActionInstall: "Install", ActionUpgrade: "Update", ActionUninstall: "Uninstall"}[sw.Action]
	s := verb + " " + sw.Package
	if sw.Version != "" {
		s += " " + sw.Version
	}
	if m := managers[sw.Manager]; m.platform == "windows" {
		s += " (" + m.name + ")"
	}
	return s
}

// args are the script's arguments.
func (sw Software) args() []string {
	if sw.Manager == ManagerOffice && sw.Office != nil {
		if res, err := office.Validate(office.Action(sw.Action), *sw.Office, office.Env{}); err == nil {
			if arg, err := res.ScriptArg(0); err == nil {
				return []string{arg}
			}
		}
	}
	a := []string{sw.Action, sw.Package}
	if sw.Version != "" {
		a = append(a, sw.Version)
	}
	return a
}

// SoftwareInput asks for a software action on devices.
type SoftwareInput struct {
	DeviceIDs []uuid.UUID `json:"deviceIds"`
	Software
	// TimeoutSeconds overrides DefaultSoftwareTimeout when not zero.
	TimeoutSeconds int `json:"timeoutSeconds"`
	// WaitHours is how long to wait for an offline device; zero is the
	// default.
	WaitHours int `json:"waitHours"`
	// HeldWindowEnd is as in JobInput.
	HeldWindowEnd time.Time `json:"-"`
	// Unattended is set by the server for a policy run or a scheduled step,
	// never from a request: an Office job then refuses closeApps and
	// removeOld, which would lose unsaved work or other Office versions with
	// no one watching (ADR-0105 D9).
	Unattended bool `json:"-"`
}

// checkPrivate holds a private package's action to its rules.
func (in SoftwareInput) checkPrivate(f apperr.Fields) {
	f.Check(slices.Contains([]string{ActionInstall, ActionUpgrade, ActionUninstall}, in.Action), "action", "Choose install, update or uninstall.")
	f.Check(privatePackageName.MatchString(in.Package), "package", "Enter the program's name: letters, digits and . _ - + : ( ) and spaces.")
	f.Check(in.Version == "" || (in.Action == ActionInstall && versionPattern.MatchString(in.Version)), "version", "Enter a version without spaces, such as 1.2.3.")
	if in.PackageID != "" || in.SHA256 != "" || in.InstallerType != "" || in.Size != 0 {
		_, err := uuid.Parse(in.PackageID)
		f.Check(err == nil, "packageId", "Choose a private package.")
		f.Check(sha256Hex.MatchString(in.SHA256), "sha256", "The package's SHA-256 is not valid.")
		f.Check(PrivatePlatform(in.InstallerType) != "", "installerType", "Choose msi, msix, exe, deb or rpm.")
		f.Check(in.Size > 0 && in.Size <= agentproto.MaxPrivatePackage, "size", "The package's size is not valid.")
	} else {
		f.Add("packageId", "Choose a private package.")
	}
}

func (in SoftwareInput) check(f apperr.Fields) manager {
	m, _ := in.checkWith(f, office.Env{})
	return m
}

// checkWith is check with the Office environment of the caller: the job's
// creation adds the release feed's known builds.
func (in SoftwareInput) checkWith(f apperr.Fields, env office.Env) (manager, *office.Resolved) {
	if in.Manager == ManagerOffice {
		return managers[ManagerOffice], in.checkOffice(f, env)
	}
	return in.checkOther(f), nil
}

func (in SoftwareInput) checkOther(f apperr.Fields) manager {
	if in.Manager == ManagerPrivate {
		in.checkPrivate(f)
		return manager{name: "a private package", platform: PrivatePlatform(in.InstallerType)}
	}
	m, known := managers[in.Manager]
	f.Check(known, "manager", "Choose winget, Chocolatey or the system's package manager.")
	f.Check(slices.Contains([]string{ActionInstall, ActionUpgrade, ActionUninstall}, in.Action), "action", "Choose install, update or uninstall.")
	switch {
	case in.Package == "":
		f.Add("package", "Enter the package's name.")
	case known && !m.pkg.MatchString(in.Package):
		f.Add("package", fmt.Sprintf("Enter the package name as %s writes it: letters, digits and punctuation such as . _ -, with no spaces.", m.name))
	}
	switch {
	case in.Version == "":
	case in.Action != ActionInstall:
		f.Add("version", "A version applies to installs only.")
	case !versionPattern.MatchString(in.Version):
		f.Add("version", "Enter a version without spaces, such as 1.2.3.")
	}
	return m
}

// Check reports what is wrong with a software action, as a software job's
// request would.
func (sw Software) Check(f apperr.Fields) {
	SoftwareInput{Software: sw}.check(f)
}

// CheckUnattended is Check for an action that runs with no one watching (a
// scheduled step): an Office action may not close open apps or remove other
// Office versions.
func (sw Software) CheckUnattended(f apperr.Fields) {
	SoftwareInput{Software: sw, Unattended: true}.checkWith(f, office.Env{Unattended: true})
}

// Platform is the platform the action's package manager runs on, empty for
// an unknown manager.
func (sw Software) Platform() string {
	if sw.Manager == ManagerPrivate {
		return PrivatePlatform(sw.InstallerType)
	}
	return managers[sw.Manager].platform
}

// CreateSoftwareJob installs, updates or removes a package on devices
// through their package manager (ADR-0028). It runs as a job of one of
// EasyRMM's own scripts with the package as an argument, and needs
// software.manage on every device. Every device must pass every check, or
// nothing runs.
func (s *Service) CreateSoftwareJob(ctx context.Context, c access.Caller, in SoftwareInput) (*Job, error) {
	f := apperr.Fields{}
	ids := checkDevices(f, in.DeviceIDs)
	m, resolved := in.checkWith(f, office.Env{KnownBuild: s.officeKnown, Unattended: in.Unattended})
	timeout := DefaultSoftwareTimeout
	if in.Manager == ManagerOffice {
		timeout = DefaultOfficeTimeout
	}
	if in.TimeoutSeconds != 0 {
		timeout = in.TimeoutSeconds
		checkTimeout(f, timeout)
	}
	wait := checkWait(f, in.WaitHours)
	if err := f.Err(); err != nil {
		return nil, err
	}
	sw := in.Software
	if sw.Manager == ManagerOffice {
		return s.createOffice(ctx, c, in, resolved, ids, wait, timeout)
	}
	if sw.Manager == ManagerPrivate {
		return s.createPrivate(ctx, c, in, ids, wait, timeout)
	}
	sp := &spec{
		kind: KindSoftware, software: &sw, name: sw.label(), shell: m.shell, body: m.script, args: sw.args(), timeout: timeout,
		auditAction: "device.software_action", heldWindowEnd: in.HeldWindowEnd,
		details: map[string]any{
			"action": sw.Action, "manager": sw.Manager, "package": sw.Package, "version": sw.Version,
		},
	}
	r := rule{perm: rbac.PermSoftwareManage, verb: "manage software", platforms: []string{m.platform}, runsOn: m.name + " runs on"}
	if sw.Manager == ManagerSystem {
		r.runsOn = "Linux package managers run on"
	}
	return s.create(ctx, c, wait, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		return s.targets(ctx, tx, c, ids, r)
	})
}

// createPrivate is CreateSoftwareJob for a private package (ADR-0092): a
// native job whose parameters name the package, so the agent downloads it
// from the server and checks its hash. Each device's organization must own
// the package, and the package must be what the catalog says, so that a
// request cannot name another organization's file or a different hash. The
// install settings (ADR-0119) are read from the catalog, never from the
// request.
func (s *Service) createPrivate(ctx context.Context, c access.Caller, in SoftwareInput, ids []uuid.UUID, wait, timeout int) (*Job, error) {
	sw := in.Software
	params := agentproto.PrivateInstallParams{Action: sw.Action, PackageID: sw.PackageID, Name: sw.Package,
		Version: sw.Version, InstallerType: sw.InstallerType, SHA256: sw.SHA256, Size: sw.Size}
	platform := PrivatePlatform(sw.InstallerType)
	sp := &spec{
		kind: KindSoftware, software: &sw, name: sw.label(), shell: agentproto.ShellNative, body: agentproto.NativePrivateInstall,
		args: []string{}, timeout: timeout,
		auditAction: "device.software_action", heldWindowEnd: in.HeldWindowEnd,
		details: map[string]any{
			"action": sw.Action, "manager": sw.Manager, "package": sw.Package, "version": sw.Version,
			"packageId": sw.PackageID, "sha256": sw.SHA256, "installerType": sw.InstallerType,
		},
	}
	r := rule{perm: rbac.PermSoftwareManage, verb: "manage software", platforms: []string{platform}, runsOn: "Private ." + sw.InstallerType + " packages run on"}
	return s.create(ctx, c, wait, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		var org uuid.UUID
		var sum, kind, detectKind, detectValue string
		var size int64
		var enabled bool
		err := tx.QueryRow(ctx, `SELECT organization_id, sha256, installer_type, file_size, enabled, install_args, uninstall_run,
				detect_kind, detect_value FROM software_catalog
			WHERE id = $1 AND source = 'private' AND NOT office_odt`, sw.PackageID).Scan(&org, &sum, &kind, &size, &enabled,
			&params.InstallArgs, &params.UninstallCommand, &detectKind, &detectValue)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, apperr.Invalid("packageId", "That private package does not exist.")
		} else if err != nil {
			return nil, err
		}
		if sum != sw.SHA256 || kind != sw.InstallerType || size != sw.Size {
			return nil, apperr.Invalid("packageId", "That private package has changed; reload it.")
		}
		if !enabled {
			return nil, apperr.Invalid("packageId", "That private package is turned off.")
		}
		if kind == agentproto.PackageEXE && sw.Action == ActionUninstall && params.UninstallCommand == "" {
			return nil, apperr.Invalid("action", "This .exe package has no uninstall command, so EasyRMM cannot remove it. Add one to the package.")
		}
		if detectKind != "" {
			params.Detect = &agentproto.DetectionRule{Kind: detectKind, Value: detectValue}
		}
		// An agent from before these settings would ignore them.
		if params.InstallArgs != "" || params.UninstallCommand != "" || params.Detect != nil {
			r.requires, r.cannot = []string{agentproto.CapPrivateInstallV2}, "install a package with these settings"
			sp.alsoRequires = r.requires
		}
		if sp.params, err = json.Marshal(params); err != nil {
			return nil, err
		}
		ts, err := s.targets(ctx, tx, c, ids, r)
		if err != nil {
			return nil, err
		}
		for _, t := range ts {
			if t.org != org {
				return nil, apperr.Invalid("packageId", "That private package belongs to another organization.")
			}
		}
		return ts, nil
	})
}
