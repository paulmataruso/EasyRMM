package scriptlib

import "testing"

// The text a Hyper-V hold keeps back (ADR-0099 section 14): scripts that restart or shut the computer down, and scripts that
// stop or restart one of the services an operation depends on. The pattern is the widened one; a script that does it by other
// means is not recognized, which is the stated limit.
func TestRestartsComputerAndStopsHyperVServices(t *testing.T) {
	restarts := []string{
		"Restart-Computer -Force\n",
		"Stop-Computer\n",
		"shutdown -r -t 0\n",
		"shutdown.exe /s /t 10\n",
		"shutdown /g\n",
		"shutdown -p\n",
		"Invoke-CimMethod -ClassName Win32_OperatingSystem -MethodName Reboot\n",
		"Invoke-CimMethod -Query $q -MethodName Win32Shutdown -Arguments @{Flags=6}\n",
		"(Get-WmiObject Win32_OperatingSystem).Win32Shutdown(6)\n",
		"$os.Reboot()\n",
		"Install-WindowsFeature Hyper-V -Restart\n",
		"RESTART-COMPUTER\n",
	}
	for _, s := range restarts {
		if !RestartsComputer(s) {
			t.Errorf("not recognized as a restart: %q", s)
		}
	}
	notRestarts := []string{
		"Get-Service\n",
		"shutdown /a\n", // aborts a countdown
		"Write-Output 'restart needed'\n",
		"Test-Path /var/run/reboot-required\n",
		"$restartRequired = $true\n",
		"Get-ComputerInfo\n",
	}
	for _, s := range notRestarts {
		if RestartsComputer(s) {
			t.Errorf("recognized as a restart: %q", s)
		}
	}
	stops := []string{
		"Stop-Service vmms\n",
		"Stop-Service -Name VMMS -Force\n",
		"Restart-Service vmcompute\n",
		"Restart-Service -Name ClusSvc\n",
		"Stop-Service bits\n",
		"Restart-Service winmgmt -Force\n",
		"net stop vmms\n",
		"net.exe stop winmgmt /y\n",
	}
	for _, s := range stops {
		if !StopsHyperVServices(s) {
			t.Errorf("not recognized as a Hyper-V service stop: %q", s)
		}
	}
	notStops := []string{
		"Get-Service vmms\n",
		"Stop-Service Spooler\n",
		"Restart-Service W32Time\n",
		"net start vmms\n",
		"Start-Service vmms\n",
		"net stop spooler\n",
	}
	for _, s := range notStops {
		if StopsHyperVServices(s) {
			t.Errorf("recognized as a Hyper-V service stop: %q", s)
		}
	}
}
