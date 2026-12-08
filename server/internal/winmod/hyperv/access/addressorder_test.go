package access

import (
	"os"
	"os/exec"
	"strings"
	"testing"
)

// The order console_info lists the host's addresses in: the IPv4 address of the default-route adapter first (the .rdp file offers
// the first one), then other IPv4 addresses, then IPv6 ones, and the addresses of internal and NAT switches last. The list is
// the one the proof of rc.32 read from the host (IPv6 first, the internal switch's 10.77.0.1, the LAN address 172.16.0.85). The
// ordering code of the body runs in PowerShell with the host's three reads replaced by stand-ins; it is skipped where pwsh is
// not installed (the CI runners have it).
func TestAddressOrderInPowerShell(t *testing.T) {
	pwsh, err := exec.LookPath("pwsh")
	if err != nil {
		t.Skip("pwsh is not installed")
	}
	body, err := os.ReadFile("src/console_info.body")
	if err != nil {
		t.Fatal(err)
	}
	text := string(body)
	from := strings.Index(text, "    $rows = @()")
	to := strings.Index(text, "    # The state, by the contract's one rule")
	if from < 0 || to < from {
		t.Fatal("the address block of console_info.body was not found")
	}
	const head = `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
function Get-NetIPAddress {
  param($ErrorAction)
  foreach ($t in @(@('2602:f7e3:0:3:ba78:8463:a82d:b2e', 'Ethernet', 12, 64), @('10.77.0.1', 'vEthernet (Internal)', 20, 24), @('fe80::1', 'Ethernet', 12, 64),
      @('172.16.0.85', 'Ethernet', 12, 24), @('192.168.9.4', 'Ethernet 2', 15, 24), @('127.0.0.1', 'Loopback', 1, 8))) {
    [pscustomobject]@{ IPAddress = $t[0]; InterfaceAlias = $t[1]; InterfaceIndex = $t[2]; PrefixLength = $t[3] }
  }
}
$defaultIf = 12
$switchTypes = @{ 'vEthernet (Internal)' = 'Internal' }
`
	const tail = `
'addresses=' + ($addresses -join ',')
'prefixes=' + ($prefixes -join ',')
'kinds=' + ($addressKinds -join ',')
'default=' + ($defaultAddresses -join ',')
`
	f := t.TempDir() + "/order.ps1"
	if err := os.WriteFile(f, []byte(head+text[from:to]+tail), 0o600); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(pwsh, "-NoProfile", "-File", f).CombinedOutput() //nolint:gosec // the script is the test's own
	if err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	got := strings.ReplaceAll(strings.TrimSpace(string(out)), "\r", "")
	want := strings.Join([]string{
		"addresses=172.16.0.85,192.168.9.4,2602:f7e3:0:3:ba78:8463:a82d:b2e,10.77.0.1",
		"prefixes=24,24,64,24",
		"kinds=physical,physical,physical,internal_switch",
		"default=172.16.0.85,2602:f7e3:0:3:ba78:8463:a82d:b2e",
	}, "\n")
	if got != want {
		t.Errorf("got\n%s\nwant\n%s", got, want)
	}
}
