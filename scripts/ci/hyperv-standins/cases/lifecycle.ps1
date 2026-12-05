# Stand-in cases of the Hyper-V lifecycle scripts (ADR-0099 sections 4 and 5.2). The harness (scripts/ci/hyperv-standins) loads
# every cases/*.ps1, and each file returns an array of cases. A case is data: the script to run, its parameters, a setup block
# that fills the stand-in module and the CIM stand-in, and what must come out. The harness runs the generated script from
# server/internal/winmod/hyperv/lifecycle/scripts with the parameters on standard input and parses the result line.
#
#   Script   the action's name (a file of lifecycle/scripts without .ps1)
#   Params   the JSON parameters
#   Setup    a script block; it gets the stand-in registry as $S: $S.AddVm(...), $S.AddService(...), $S.AddDisk(...)
#   Ok       $true for a result with ok = true, or the refusal code the result must carry
#   NoCall   names of stand-in calls that must not have been made (a refusal makes no state change)
#   Calls    names of stand-in calls that must have been made
#   Check    an optional script block that gets the parsed result and the stand-in registry and returns $true when it holds
$vm = '11111111-1111-4111-8111-111111111111'
$shutdownId = '9F8233AC-BE49-4C79-8EE3-E7E1985B2077'
$want = '{"vmId":"' + $vm + '","vmName":"guest"}'

@(
    @{
        Name = 'shut down with the Shutdown service disabled gives no_integration and makes no state call'
        Script = 'vm_shutdown'; Params = $want; Ok = 'no_integration'
        Setup = { param($S) $S.AddVm($vm, 'guest', 'Running'); $S.AddService($vm, $shutdownId, $false, 'Ok') }
        NoCall = @('Msvm_ShutdownComponent.InitiateShutdown', 'Msvm_ComputerSystem.RequestStateChange')
    }
    @{
        Name = 'restart with an unhealthy Shutdown service gives no_integration and makes no state call'
        Script = 'vm_restart'; Params = $want; Ok = 'no_integration'
        Setup = { param($S) $S.AddVm($vm, 'guest', 'Running'); $S.AddService($vm, $shutdownId, $true, 'Degraded') }
        NoCall = @('Msvm_ShutdownComponent.InitiateReboot', 'Msvm_ComputerSystem.RequestStateChange')
    }
    @{
        Name = 'a clustered VM is refused and nothing is called'
        Script = 'vm_start'; Params = $want; Ok = 'clustered_vm'
        Setup = { param($S) $S.AddVm($vm, 'guest', 'Off', @{ IsClustered = $true }) }
        NoCall = @('Msvm_ComputerSystem.RequestStateChange')
    }
    @{
        Name = 'a name with wildcards finds no VM'
        Script = 'vm_start'; Params = '{"vmId":"*","vmName":"guest"}'; Ok = 'not_found'
        Setup = { param($S) $S.AddVm($vm, 'guest', 'Off') }
        NoCall = @('Msvm_ComputerSystem.RequestStateChange')
    }
    @{
        Name = 'start asks for state 2 and returns the VM as running'
        Script = 'vm_start'; Params = $want; Ok = $true
        Setup = { param($S) $S.AddVm($vm, 'guest', 'Off') }
        Calls = @('Msvm_ComputerSystem.RequestStateChange')
    }
    @{
        Name = 'delete refuses a VM that is not off'
        Script = 'vm_delete'; Params = $want; Ok = 'vm_running'
        Setup = { param($S) $S.AddVm($vm, 'guest', 'Running') }
        NoCall = @('Hyper-V\Remove-VM')
    }
    @{
        Name = 'delete keeps a parent another VM uses and the ISO, and deletes the private chain'
        Script = 'vm_delete'; Params = '{"vmId":"' + $vm + '","vmName":"guest","deleteFiles":true}'; Ok = $true
        Setup = {
            param($S)
            $S.AddVm($vm, 'guest', 'Off')
            $S.AddDisk('C:\HyperV\guest\guest.avhdx', 'C:\HyperV\base.vhdx', $vm)
            $S.AddDisk('C:\HyperV\base.vhdx', '', '')
            $S.AddVm('22222222-2222-4222-8222-222222222222', 'other', 'Off')
            $S.AttachDisk('22222222-2222-4222-8222-222222222222', 'C:\HyperV\base.vhdx')
            $S.AttachDvd($vm, 'C:\ISO\setup.iso')
        }
        Check = {
            param($r, $S)
            ($r.data.deleted -contains 'C:\HyperV\guest\guest.avhdx') -and
            (-not ($r.data.deleted -contains 'C:\HyperV\base.vhdx')) -and
            (-not ($r.data.deleted -contains 'C:\ISO\setup.iso')) -and
            (@($r.data.kept | Where-Object { $_.path -eq 'C:\HyperV\base.vhdx' -and $_.reason -eq 'shared' }).Count -eq 1)
        }
    }
)
