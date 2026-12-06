package hvrelay

// hostScript is the one read-only script the Windows host view runs: Hyper-V's own configuration for the VM named in the
// environment (a GUID the Go side validated), the host's interfaces and addresses, and the neighbour table. It changes nothing,
// reads nothing from the guest, and runs as the agent's account (SYSTEM) in Windows PowerShell with no profile.
const hostScript = `
$ErrorActionPreference = 'Stop'
$id = $env:EASYRMM_HVRELAY_VMID
$out = [ordered]@{ vm = $null; ifs = @(); neighbors = @() }
$cs = @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_ComputerSystem -Filter ("Name='" + $id.ToUpperInvariant() + "'"))
if ($cs.Count -eq 1) {
    $c = $cs[0]
    $state = 'Other'
    switch ([int]$c.EnabledState) { 2 { $state = 'Running' } 3 { $state = 'Off' } 32768 { $state = 'Paused' } 32769 { $state = 'Saved' } 32770 { $state = 'Starting' } 32774 { $state = 'Stopping' } 32773 { $state = 'Saving' } 32777 { $state = 'Resuming' } }
    if ($state -eq 'Running' -and [int]$c.HealthState -ge 25) { $state = 'RunningCritical' }
    $shielded = $true
    try {
        $sd = @(Get-CimAssociatedInstance -InputObject $c -ResultClassName Msvm_VirtualSystemSettingData | Where-Object { $_.VirtualSystemType -eq 'Microsoft:Hyper-V:System:Realized' })
        $shielded = $false
        foreach ($s in $sd) {
            foreach ($sec in @(Get-CimAssociatedInstance -InputObject $s -ResultClassName Msvm_SecuritySettingData -ErrorAction SilentlyContinue)) {
                if ($sec.ShieldingRequested -eq $true) { $shielded = $true }
            }
        }
    } catch { $shielded = $true }
    $adapters = @()
    $vm = @(Hyper-V\Get-VM -Id ([guid]$id) -ErrorAction SilentlyContinue)
    if ($vm.Count -eq 1) {
        foreach ($n in @(Hyper-V\Get-VMNetworkAdapter -VM $vm[0])) {
            $adapters += [ordered]@{ mac = [string]$n.MacAddress; switch = [string]$n.SwitchName; switchType = '' }
        }
    }
    $out.vm = [ordered]@{ id = ([string]$c.Name).ToLowerInvariant(); name = [string]$c.ElementName; state = $state; shielded = $shielded; adapters = $adapters }
}
$byAlias = @{}
foreach ($m in @(Hyper-V\Get-VMNetworkAdapter -ManagementOS -ErrorAction SilentlyContinue)) { $byAlias['vEthernet (' + $m.Name + ')'] = [string]$m.SwitchName }
foreach ($i in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
    $props = $i.GetIPProperties()
    $idx = 0
    try { $idx = [int]$props.GetIPv4Properties().Index } catch { $idx = 0 }
    if ($idx -eq 0) { try { $idx = [int]$props.GetIPv6Properties().Index } catch { $idx = 0 } }
    if ($idx -eq 0) { continue }
    $list = @($props.UnicastAddresses | ForEach-Object { ([string]$_.Address.ToString()) + '/' + [string]$_.PrefixLength })
    $sw = ''
    if ($byAlias.ContainsKey([string]$i.Name)) { $sw = $byAlias[[string]$i.Name] }
    $out.ifs += [ordered]@{ index = $idx; alias = [string]$i.Name; switch = $sw; addrs = $list }
}
foreach ($n in @(Get-NetNeighbor -ErrorAction SilentlyContinue)) {
    $out.neighbors += [ordered]@{ addr = [string]$n.IPAddress; mac = [string]$n.LinkLayerAddress; ifIndex = [int]$n.InterfaceIndex; state = [int]$n.State }
}
[Console]::Out.Write(($out | ConvertTo-Json -Depth 6 -Compress))
`
