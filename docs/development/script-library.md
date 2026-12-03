# Writing scripts for the built-in library

EasyRMM ships with a library of scripts for everyday administration
([ADR-0094](../architecture/adr/0094-the-built-in-script-library.md)). This
page is for whoever adds a script to it or changes one. The rules below are
checked by `go test ./server/internal/scriptlib/`; the checks are tripwires,
not a review. **A script ships only after a person has read every line of it
and it has run on a real computer.**

## Where things are

```
server/internal/scriptlib/
  library/<platform>/<category-folder>/index.json   what the folder's scripts are
  library/<platform>/<category-folder>/<name>.ps1   the scripts (.sh on Linux)
  testdata/cases/<platform>/<category-folder>.json  how each script is run in tests
scripts/dev/script-library/                         the harness that runs them on a test computer
```

`<platform>` is `windows` or `linux`. A category folder is the category's
name in lower case with dashes (`disk-and-storage`). The categories are a
fixed list (`scriptlib.Categories`).

## A script's entry in `index.json`

```json
{
  "key": "win.disk.space-check",
  "file": "disk-space-check.ps1",
  "name": "Disk space check",
  "category": "Disk and storage",
  "shell": "powershell",
  "timeoutSeconds": 120,
  "effect": "check",
  "summary": "Lists the size and free space of every fixed disk volume.",
  "failsWhen": "a volume has less free space than the threshold",
  "arguments": [
    {"name": "ThresholdPercent", "value": "a number from 1 to 99", "default": "10",
     "description": "The least free space, in percent of the volume, that is still fine."}
  ]
}
```

| Field | What it is |
|---|---|
| `key` | The script's name for good: `win.<area>.<name>` or `linux.<area>.<name>`, lower-case words joined by dashes. It never changes and is never reused: an installation's favourites and history hang on it. |
| `name` | What the console lists, at most 80 characters, sentence case, no full stop. Say what it does, not how: "Flush the DNS cache", "Disk space check", "Installed software". Unique within a platform. |
| `shell` | `powershell` (Windows PowerShell 5.1) on Windows, `bash` on Linux. Not PowerShell 7: not every computer has it. `cmd` and `python3` only where there is a reason. |
| `timeoutSeconds` | Generous: three times what it takes on a slow computer, at least 60. |
| `effect` | `read` (reports, changes nothing), `check` (reports, changes nothing, fails when something is wrong) or `change`. |
| `summary` | One or two full sentences for an operator: what it shows or does, and when that is useful. |
| `failsWhen` | Checks only. Completes "The run fails (exit code 1) when …": no capital, no full stop. |
| `changes` | Changes only. Completes "Changes the computer: …": exactly what is changed, whether anything else is touched, whether a restart is needed. |
| `dryRun` | `true` when the script takes `-WhatIf` (Linux: `--dry-run`); then `WhatIf` (`DryRun`) is also in `arguments` as a switch. |
| `requires` | A sentence, when not every computer of the platform qualifies: "A domain controller." |
| `arguments` | Every parameter the script declares, and no other. `value` says what to type; `default`, `required` or `switch` as fits. `description` is a sentence. |
| `notes` | Anything else the person running it must know, in sentences. |

The console's description is composed from these, so say each thing once and
in its field.

## What a script is

1. **One file, complete in itself.** No modules to install, nothing
   downloaded, nothing dot-sourced. Small helper functions are repeated in
   each script that needs them.
2. **It runs as the agent runs it**: as SYSTEM (root on Linux), with no
   user signed in, no window, no profile, no input, and its working folder
   deleted afterwards. Never ask a question. Anything about "the user" is
   about *every* user: enumerate profiles and loaded registry hives.
3. **Plain text out.** Sections headed `== Title ==`, tables that are not
   cut off, and a last line that starts `Result: ` and says in one sentence
   what was found or done. Plain ASCII only: no typographic quotes, no
   accents, no box drawing.
4. **Exit codes mean something.** `0`: it did what it is for. `1`: a check
   found a problem, or a change did not happen. On Linux `2`: the arguments
   were not understood. Something that does not apply to this computer
   (no printer, not a domain member) is *not* a failure: say so in the
   result line and exit `0`.
5. **Arguments are few and have defaults** wherever a default makes sense.
   The console's Run dialog takes one argument per line, so `-Days 30` is
   typed as two lines. Never an argument for a password or a key.
6. **Fast and bounded.** No unbounded walk of a disk, no listing of ten
   thousand rows. Cap what is printed (say how many more there are).
7. **A change says what it changed**, and is safe to run twice. A change
   that is hard to undo (deleting, uninstalling, disabling an account,
   renaming, restarting) takes `-WhatIf`.

## What no built-in script does

The tests refuse these, and a reviewer refuses what the tests cannot see:

- run text as code, or code from the internet (`Invoke-Expression`, encoded
  commands, downloads, `curl | sh`, installing PowerShell modules);
- turn protection off or work around it: Defender settings and exclusions,
  the firewall, User Account Control, SELinux, the audit policy;
- read or set secrets: account passwords, saved Wi-Fi passwords, BitLocker
  recovery passwords (EasyRMM has a keystore for those), stored
  credentials, private keys;
- clear or remove logs;
- change disks, partitions or the boot configuration;
- install operating system updates or change the update policy: that is the
  patching engine's work;
- restart or shut down, outside *Power and restart* (say that a restart is
  needed instead);
- make web requests, outside the *Network* scripts that test a connection,
  and then only to the address an argument names.

## Windows PowerShell

Every script starts exactly like this:

```powershell
<#
.SYNOPSIS
One sentence: what it shows or does.

.DESCRIPTION
EasyRMM built-in script win.area.name. Read-only.
Exit code 0: ... Exit code 1: ...
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 365)]
    [int]$Days = 30
)

$ErrorActionPreference = 'Stop'
```

A script without parameters has `param()`. A script with a dry run has
`[CmdletBinding(SupportsShouldProcess)]` and wraps each change in
`if ($PSCmdlet.ShouldProcess('<what>', '<verb>')) { ... }`.

It must run on Windows PowerShell 5.1, on Windows 10, Windows 11 and Windows
Server 2016 and later. What goes wrong most:

- **One object is not a list.** `$x = Get-Thing | Where-Object ...` has no
  `.Count` when one object comes back, and is `$null` when none does. Wrap
  what you count or index in `@( ... )`.
- **Tables are cut at 80 columns** when there is no window. Never let
  `Format-Table` write by itself; use the helper:

  ```powershell
  function Write-Table {
      param($Rows)
      ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
  }
  ```
- **A program's error output ends the script** when
  `$ErrorActionPreference` is `Stop` and its output is redirected. Run
  programs (`netsh`, `sc.exe`, `dism`, `w32tm`, ...) through a helper that
  sets `Continue` around the call, folds error output in, and keeps the
  exit code:

  ```powershell
  function Invoke-Native {
      param([string]$File, [string[]]$Arguments)
      $previous = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
      $script:NativeExit = $LASTEXITCODE
      $lines
  }
  ```
- **`-WhatIf` reaches further than the script's own changes.** A script
  started with `-File` runs in the global scope, so `-WhatIf` also applies
  to what PowerShell does on the way: the first `Get-CimInstance` loads
  the CimCmdlets module, whose set-up then prints a dozen `What if:
  Performing the operation "Set Alias" ...` lines ahead of the script's
  output. In a script with a dry run, load the modules it uses before
  anything else, with the preference off for just that:

  ```powershell
  if ($WhatIfPreference) {
      $WhatIfPreference = $false
      Import-Module -Name CimCmdlets
      $WhatIfPreference = $true
  }
  ```

  Other modules do the same on first use (NetTCPIP prints `"New Alias"`
  lines): name each one the script uses in that `Import-Module`.
  `Invoke-CimMethod` honours the preference too, **also for a method
  that only reads** (`GetOwner`, `GetConversionStatus`): under `-WhatIf`
  it prints a `What if:` line and does not call it, so the dry run goes
  on without the answer. Give such a call `-WhatIf:$false`.
  Put the preference back, as here: every change is wrapped in
  `ShouldProcess`, and the preference is the second line of defence for
  one that was not. Run the dry case with `--show` and read it: nothing
  but the script's own lines may be there.
- **No PowerShell 7 syntax**: no `? :`, `??`, `&&`, `||`, `-Parallel`, no
  `Get-Error`. `Get-CimInstance`, not `Get-WmiObject`. Never
  `Win32_Product`: asking it makes Windows Installer check every product.
- **Dates and numbers** print the same everywhere: `ToString('yyyy-MM-dd
  HH:mm')`, `[math]::Round(...)`. Do not rely on the computer's language:
  match event IDs and property values, not message text.
- **Something missing is normal**: a cmdlet a Windows edition lacks, a
  feature that is off, an empty event log. Use `-ErrorAction
  SilentlyContinue` where nothing found is an answer, and say "none".
- **32-bit and 64-bit**: software is in both
  `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall` and
  `HKLM:\SOFTWARE\WOW6432Node\...`; the agent's PowerShell is 64-bit.

## Linux

```bash
#!/usr/bin/env bash
# One sentence: what it shows or does.
#
# EasyRMM built-in script linux.area.name. Read-only.
# Exit code 0: ... Exit code 1: ... Exit code 2: the arguments were not understood.
set -u
```

- `shellcheck` must pass with no message.
- Options are long (`--threshold-percent 10`, `--dry-run`), parsed with a
  `while`/`case` loop; anything unknown is exit `2`.
- It must work on Debian and Ubuntu and on the RHEL family (Rocky, Alma,
  Fedora): look for the tool (`command -v apt-get`, `dnf`) and say plainly
  when the computer has neither. No `set -e`: check what matters and say
  what failed.
- A tool that is not installed (`smartctl`, `docker`) is "not applicable",
  exit `0`. Do not install it.

## Test cases

Each script has at least one case in
`testdata/cases/<platform>/<category-folder>.json`:

```json
{"key": "win.disk.space-check", "file": "disk-and-storage/disk-space-check.ps1",
 "args": ["-ThresholdPercent", "99"], "expect": [1], "timeoutSeconds": 120, "run": "always"}
```

- `expect` is the exit codes that are right **on a healthy, freshly
  installed Windows 11 Enterprise (or Debian 13) computer** that is not in a
  domain. Where the answer depends on the computer, list both and say why
  in `note`.
- `run` is `always` (safe on a test computer every time: every read and
  check, and changes that leave nothing behind), `dry` (a change that is
  run with `-WhatIf` only) or `manual` (needs a person: it restarts the
  computer, or needs a role or a fixture the test computer does not have;
  say which in `note`). A dry run that itself needs a fixture is a
  `manual` case with the `-WhatIf` argument.
- A change that is safe to really run on a test computer should have both
  a dry case and a real one.

- `stderrOk` is `true` where the script writes to standard error by design
  (a Linux script that refuses its arguments). Otherwise anything on
  standard error fails the case: a script that works says nothing there.

## Checking a folder

```sh
# The rules, and that every script has a case (one folder, or leave -run out for all):
go test ./server/internal/scriptlib/ -run 'TestEachFolder/windows/network'

# Without running anything: the PowerShell parser and PSScriptAnalyzer for
# Windows PowerShell 5.1 (in a container), shellcheck for Linux.
scripts/dev/script-library/analyze.sh network

# On a Windows test computer, as SYSTEM, the way the agent starts a script:
WINRM_HOST=... WINRM_USER=... WINRM_PASS=... \
  scripts/dev/script-library/run-on-vm.py server/internal/scriptlib/testdata/cases/windows/network.json --show

# Linux: as root in Debian 13 and Rocky Linux 9 containers that run systemd.
scripts/dev/script-library/run-in-container.py server/internal/scriptlib/testdata/cases/linux/network.json --show
```

`--only win.network.ping` runs one script's cases; `--manual` includes the
cases a person must run. The Windows runner only ever goes against a
computer made for tests: it runs changes for real.

## Before it ships

- [ ] Read every line. Would you run it on a customer's server at 3 p.m.?
- [ ] `go test ./server/internal/scriptlib/` passes.
- [ ] It ran on a real computer as SYSTEM (root), with and without its
      arguments, and its output is what the description promises.
- [ ] A change was run twice, and with `-WhatIf` it changed nothing.
- [ ] The name, summary and arguments read well in the console.
