//go:build windows

package roles

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

// localBudget bounds the registry and service reads together; the Defender
// query has its own deadline (ADR-0073).
const (
	localBudget    = 2 * time.Second
	defenderBudget = 10 * time.Second
)

// Read collects what Evaluate decides from. The registry and service
// reads are local; the one WMI call for Defender runs in a child process
// that is killed after defenderBudget, and a failure of it is reported as
// an unknown Defender, not as an error.
func Read(ctx context.Context) (Inputs, error) {
	local, cancel := context.WithTimeout(ctx, localBudget)
	defer cancel()
	in := Inputs{Services: map[string]Service{}}
	pt, err := regString(`SYSTEM\CurrentControlSet\Control\ProductOptions`, "ProductType")
	if err != nil {
		return Inputs{}, err
	}
	in.ProductType = pt
	m, err := mgr.Connect()
	if err != nil {
		return Inputs{}, err
	}
	defer func() { _ = m.Disconnect() }()
	for _, name := range []string{"NTDS", "CertSvc", "DNS", "DHCPServer", "LanmanServer", "Spooler", "wbengine", "WinDefend", "fhsvc", "vmms", "ClusSvc", "adfssrv", "IAS"} {
		if local.Err() != nil {
			return Inputs{}, local.Err()
		}
		in.Services[name] = serviceState(m, name)
	}
	in.CAConfigured = regHasSubKey(`SYSTEM\CurrentControlSet\Services\CertSvc\Configuration`)
	in.DHCPParameters = regKeyExists(`SYSTEM\CurrentControlSet\Services\DHCPServer\Parameters`)
	// The shares the server holds are the values of one key; administrative
	// shares (C$, ADMIN$) and IPC$ are not stored there, and Print$ is
	// told apart for the print role.
	for _, share := range regValueNames(`SYSTEM\CurrentControlSet\Services\LanmanServer\Shares`) {
		switch {
		case strings.EqualFold(share, "Print$"):
			in.PrintShared = true
		case !strings.HasSuffix(share, "$"):
			in.Shares++
		}
	}
	in.PrintShared, in.PrintQueue = printerState()
	if in.ProductType == ProductServer || in.ProductType == ProductController {
		features := queryServerFeatures(ctx)
		in.PrintFeature = features[featurePrintServer]
		in.ADRMSFeature = features[featureADRMSServer]
		in.ADRMSConfigured = in.ADRMSFeature && regKeyExists(`SOFTWARE\Microsoft\DRMS\ConnectionString`)
	}
	in.GroupPolicyModule = systemModuleInstalled("GroupPolicy")
	if in.Services["adfssrv"].Installed() {
		in.ADFSModule = systemModuleInstalled("ADFS")
		in.ADFSConfigured = regDWORD(`SOFTWARE\Microsoft\ADFS`, "FSConfigurationStatus") == adfsConfigured
	}
	in.ADLDSInstalled = adldsInstalled()
	if in.Services["WinDefend"].Installed() {
		in.Defender = queryDefender(ctx)
	}
	return in, nil
}

// serviceState opens the service for reading its status only: the default
// access, all of it, is refused for a protected service such as WinDefend,
// which then looked as if it were not installed.
func serviceState(m *mgr.Mgr, name string) Service {
	n, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return Missing
	}
	h, err := windows.OpenService(m.Handle, n, windows.SERVICE_QUERY_STATUS)
	if err != nil {
		if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
			return Missing
		}
		// The service is there; what it is doing cannot be read.
		return Stopped
	}
	s := &mgr.Service{Name: name, Handle: h}
	defer func() { _ = s.Close() }()
	st, err := s.Query()
	if err != nil {
		return Stopped
	}
	if st.State == svc.Running {
		return Running
	}
	return Stopped
}

func regString(path, name string) (string, error) {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.QUERY_VALUE)
	if err != nil {
		return "", err
	}
	defer func() { _ = k.Close() }()
	v, _, err := k.GetStringValue(name)
	return v, err
}

func regKeyExists(path string) bool {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.QUERY_VALUE)
	if err != nil {
		return false
	}
	_ = k.Close()
	return true
}

func regHasSubKey(path string) bool {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.ENUMERATE_SUB_KEYS)
	if err != nil {
		return false
	}
	defer func() { _ = k.Close() }()
	names, err := k.ReadSubKeyNames(1)
	return err == nil && len(names) > 0
}

func regValueNames(path string) []string {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.QUERY_VALUE)
	if err != nil {
		return nil
	}
	defer func() { _ = k.Close() }()
	names, _ := k.ReadValueNames(-1)
	return names
}

// printerShared is the PRINTER_ATTRIBUTE_SHARED bit of a printer's
// Attributes value.
const printerShared = 0x8

// printerState reads the printer queues: whether one is shared, and whether
// one is on a real port. It is only a guess at what an admin set up, so a
// queue that cannot be read is skipped.
func printerState() (shared, queue bool) {
	const path = `SYSTEM\CurrentControlSet\Control\Print\Printers`
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.ENUMERATE_SUB_KEYS)
	if err != nil {
		return false, false
	}
	defer func() { _ = k.Close() }()
	names, _ := k.ReadSubKeyNames(-1)
	for _, n := range names {
		p, err := registry.OpenKey(registry.LOCAL_MACHINE, path+`\`+n, registry.QUERY_VALUE)
		if err != nil {
			continue
		}
		v, _, aerr := p.GetIntegerValue("Attributes")
		port, _, perr := p.GetStringValue("Port")
		_ = p.Close()
		if aerr == nil && v&printerShared != 0 {
			shared = true
		}
		if perr == nil && realPrintPort(port) {
			queue = true
		}
	}
	return shared, queue
}

// The role services asked for in Win32_ServerFeature (Windows Server only), by ID.
const (
	featurePrintServer = 135
	featureADRMSServer = 253
)

// serverFeaturesScript prints the IDs, of the ones asked for, that are installed.
const serverFeaturesScript = `$ErrorActionPreference='Stop'; Get-CimInstance -ClassName Win32_ServerFeature -Filter 'ID=135 OR ID=253' | ForEach-Object { $_.ID }`

// queryServerFeatures says which of those role services are installed; a failed query says none.
func queryServerFeatures(ctx context.Context) map[int]bool {
	ctx, cancel := context.WithTimeout(ctx, defenderBudget)
	defer cancel()
	exe, err := windows.KnownFolderPath(windows.FOLDERID_System, 0)
	if err != nil {
		return nil
	}
	cmd := exec.CommandContext(ctx, exe+`\WindowsPowerShell\v1.0\powershell.exe`, "-NoProfile", "-NonInteractive", "-Command", serverFeaturesScript) //nolint:gosec // fixed command
	out, err := cmd.Output()
	if err != nil {
		return nil
	}
	found := map[int]bool{}
	for _, line := range strings.Fields(string(out)) {
		if id, err := strconv.Atoi(line); err == nil {
			found[id] = true
		}
	}
	return found
}

const defenderScript = `$ErrorActionPreference='Stop'; Get-CimInstance -Namespace root/Microsoft/Windows/Defender -ClassName MSFT_MpComputerStatus | Select-Object -First 1 AMRunningMode,AMProductVersion | ConvertTo-Json -Compress`

func queryDefender(ctx context.Context) Defender {
	ctx, cancel := context.WithTimeout(ctx, defenderBudget)
	defer cancel()
	exe, err := windows.KnownFolderPath(windows.FOLDERID_System, 0)
	if err != nil {
		return Defender{}
	}
	cmd := exec.CommandContext(ctx, exe+`\WindowsPowerShell\v1.0\powershell.exe`, "-NoProfile", "-NonInteractive", "-Command", defenderScript) //nolint:gosec // fixed command
	out, err := cmd.Output()
	if err != nil {
		return Defender{}
	}
	d, err := ParseDefender(out)
	if err != nil {
		return Defender{}
	}
	return d
}

// systemModuleInstalled says whether a PowerShell module that Windows ships (the Group Policy Management tools, AD FS)
// is on this computer.
func systemModuleInstalled(name string) bool {
	dir, err := windows.GetSystemDirectory()
	if err != nil {
		return false
	}
	_, err = os.Stat(filepath.Join(dir, "WindowsPowerShell", "v1.0", "Modules", name, name+".psd1"))
	return err == nil
}

// adfsConfigured is the value of HKLM\SOFTWARE\Microsoft\ADFS FSConfigurationStatus on a configured federation server.
const adfsConfigured = 2

// regDWORD reads a number from the registry; 0 when it is not there.
func regDWORD(path, name string) uint64 {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.QUERY_VALUE)
	if err != nil {
		return 0
	}
	defer func() { _ = k.Close() }()
	v, _, err := k.GetIntegerValue(name)
	if err != nil {
		return 0
	}
	return v
}

// adldsInstalled says whether the AD LDS role's setup program is on this computer.
func adldsInstalled() bool {
	dir, err := windows.GetWindowsDirectory()
	if err != nil {
		return false
	}
	_, err = os.Stat(filepath.Join(dir, "ADAM", "adaminstall.exe"))
	return err == nil
}
