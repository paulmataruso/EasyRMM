$ErrorActionPreference='Continue'
$vmName='__VM__'
$ns='root\virtualization\v2'
$vm = Get-VM -Name $vmName
$cs = Get-CimInstance -Namespace $ns -ClassName Msvm_ComputerSystem -Filter "Name='$($vm.Id)'"
function Kv($xml) {
  $o=@()
  if (-not $xml) { return ,$o }
  foreach ($x in @($xml)) {
    $d=[xml]$x
    $n = $d.INSTANCE.PROPERTY | ? { $_.NAME -eq 'Name' } | % { $_.InnerText }
    $v = $d.INSTANCE.PROPERTY | ? { $_.NAME -eq 'Data' } | % { $_.InnerText }; $src = $d.INSTANCE.PROPERTY | ? { $_.NAME -eq 'Source' } | % { $_.InnerText }
    $o += [pscustomobject]@{ Name=$n; Data=$v; Source=$src }
  }
  return ,$o
}
# KVP: guest items, no guest credential
$kvp = Get-CimAssociatedInstance -InputObject $cs -ResultClassName Msvm_KvpExchangeComponent
$gi = Kv $kvp.GuestIntrinsicExchangeItems
$ge = Kv $kvp.GuestExchangeItems
# guest adapter configuration, via each synthetic NIC's setting data
$sd = Get-CimAssociatedInstance -InputObject $cs -ResultClassName Msvm_VirtualSystemSettingData -ea 0 | ? { $_.VirtualSystemType -eq 'Microsoft:Hyper-V:System:Realized' }
$ports = @(); $gnac=@()
if ($sd) {
  $ports = Get-CimAssociatedInstance -InputObject $sd -ResultClassName Msvm_SyntheticEthernetPortSettingData
  foreach ($p in $ports) {
    $gnac += Get-CimAssociatedInstance -InputObject $p -ResultClassName Msvm_GuestNetworkAdapterConfiguration -ea 0
  }
}
$nic = Get-VMNetworkAdapter -VMName $vmName
$nei = Get-NetNeighbor -InterfaceAlias 'vEthernet (EasyRMM-Test-Internal)' -ea 0 | select IPAddress,LinkLayerAddress,State,AddressFamily,InterfaceAlias
$out = [ordered]@{
  capturedAt = (Get-Date).ToUniversalTime().ToString('o')
  vm = [ordered]@{ name=$vm.Name; id=$vm.Id.ToString(); state=$vm.State.ToString(); generation=$vm.Generation; heartbeat=$vm.Heartbeat.ToString(); integrationServices=@($vm.VMIntegrationService | select Name,Enabled,PrimaryStatusDescription,SecondaryStatusDescription) }
  msvmComputerSystem = [ordered]@{ Name=$cs.Name; ElementName=$cs.ElementName; EnabledState=$cs.EnabledState; HealthState=$cs.HealthState; OperationalStatus=@($cs.OperationalStatus) }
  getVMNetworkAdapter = @($nic | select Name,MacAddress,SwitchName,@{n='IPAddresses';e={@($_.IPAddresses)}},@{n='Status';e={@($_.Status)}},Connected)
  syntheticEthernetPortSettingData = @($ports | select InstanceID,ElementName,Address,StaticMacAddress,Connection)
  msvmGuestNetworkAdapterConfiguration = @($gnac | select InstanceID,IPAddresses,Subnets,DefaultGateways,DNSServers,DHCPEnabled,ProtocolIFType)
  kvpGuestIntrinsicItems = $gi
  kvpGuestItems = $ge
  kvpRawXmlLengths = [ordered]@{ intrinsic = (@($kvp.GuestIntrinsicExchangeItems) | % { $_.Length }); guest=(@($kvp.GuestExchangeItems) | % { $_.Length }) }
  neighbourTable = @($nei)
}
$out | ConvertTo-Json -Depth 6
