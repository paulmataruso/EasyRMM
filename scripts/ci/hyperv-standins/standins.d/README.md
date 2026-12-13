Stand-in stubs of one Hyper-V work package: `<area>.ps1`. `standins.ps1` dot-sources every `*.ps1` here, in name order, inside the
Hyper-V stand-in module (so a file can add functions and use `$script:Vms`, `$script:Switches`, `$script:Snaps`). Keep to your own file.
