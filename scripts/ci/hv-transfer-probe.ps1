$ErrorActionPreference = 'Continue'
$ns = 'root\virtualization\v2'
Write-Host (Get-CimInstance Win32_OperatingSystem).Caption (Get-CimInstance Win32_OperatingSystem).BuildNumber
function Show-Class([string]$Name, [string[]]$Props) {
    $c = Get-CimClass -Namespace $ns -ClassName $Name
    Write-Host "== $Name"
    foreach ($p in $c.CimClassProperties) {
        if ($Props -and $Props -notcontains $p.Name) { continue }
        $vm = ''; $v = ''
        foreach ($q in $p.Qualifiers) { if ($q.Name -eq 'ValueMap') { $vm = ($q.Value -join ',') } if ($q.Name -eq 'Values') { $v = ($q.Value -join ' | ') } }
        Write-Host ("  {0} [{1}] map={2} values={3}" -f $p.Name, $p.CimType, $vm, $v)
    }
}
function Show-Method([string]$Class, [string]$Method) {
    $c = Get-CimClass -Namespace $ns -ClassName $Class
    $m = $c.CimClassMethods[$Method]
    Write-Host "== $Class.$Method"
    foreach ($p in $m.Parameters) {
        $q = ($p.Qualifiers | ForEach-Object { $_.Name }) -join ','
        Write-Host ("  {0} [{1}] {2}" -f $p.Name, $p.CimType, $q)
    }
}
Show-Class 'Msvm_VirtualSystemExportSettingData'
Show-Class 'Msvm_VirtualSystemMigrationSettingData'
Show-Method 'Msvm_VirtualSystemManagementService' 'ExportSystemDefinition'
Show-Method 'Msvm_VirtualSystemManagementService' 'ImportSystemDefinition'
Show-Method 'Msvm_VirtualSystemManagementService' 'ValidatePlannedSystem'
Show-Method 'Msvm_VirtualSystemManagementService' 'RealizePlannedSystem'
Show-Method 'Msvm_VirtualSystemManagementService' 'ModifyResourceSettings'
Show-Method 'Msvm_VirtualSystemManagementService' 'DestroySystem'
Show-Method 'Msvm_VirtualSystemMigrationService' 'MigrateVirtualSystemToHost'
Show-Method 'Msvm_ConcreteJob' 'GetErrorEx'
Show-Class 'Msvm_EthernetPortAllocationSettingData' @('HostResource','Parent','Connection','ElementName')
Show-Class 'Msvm_StorageAllocationSettingData' @('HostResource','Parent','ResourceType','ResourceSubType')
Show-Class 'Msvm_PlannedComputerSystem' @('Name','ElementName')
