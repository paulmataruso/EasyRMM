# ADR-0094: The built-in script library

* Status: Accepted (2026-12-02); implemented (2026-12-03): 211 scripts; amended 2026-12-04 (one exception, Install Chocolatey): 212 scripts.
* Builds on: ADR-0017 (jobs), ADR-0064 (PowerShell on Windows), ADR-0067
  (a run's full output).

## Context
A new installation's Scripts module was empty. Everything a technician does
with a script on the first day (how full is the disk, who is signed in, why
did the service not start, restart the spooler) had to be written first, and
every installation wrote its own, each a little differently and none of them
tested anywhere but on the computer it was written for.

Other products of this kind ship a script library, and their users lean on
it. Those libraries are collections: scripts of many authors and ages, in
many styles, some of which fetch and run code from the internet, turn
protection off or print passwords. A script that EasyRMM ships runs as
SYSTEM on customers' computers under EasyRMM's name, so each one has to be
held to one standard.

## Decision
* **The library is part of the server.** It is files under
  `server/internal/scriptlib/library`: a folder per platform (`windows`,
  `linux`) and category, each with an `index.json` that describes the
  folder's scripts, compiled into the server binary. Nothing is fetched at
  run time, so an installation without internet access has the whole
  library, and what a release ships is exactly what was reviewed.
* **Every script was written for it**, in one style, by this project and
  under its licence. Other products' catalogs were read to see what
  administrators expect to find, and for nothing else.
* **A script is described, not just named.** Its index entry says what it
  does, whether it only reads (`read`), reads and fails when something is
  wrong (`check`) or changes the computer (`change`), what exactly a change
  changes, when a check fails, what it needs, and every argument with its
  default. The console's description is composed from these, so that a
  technician reads the same things in the same order for every script. A
  change that is hard to undo takes `-WhatIf` (`--dry-run` on Linux) and
  then only says what it would do.
* **The library has rules, and the build enforces them.**
  `go test ./server/internal/scriptlib/` loads the library and refuses a
  script that does not hold to its form (documented parameters, strict
  error handling, plain ASCII, Windows PowerShell 5.1) or that does
  something no built-in script does:
  * run text as code, or code from the internet (one exception, below);
  * turn protection off or work around it (Microsoft Defender's settings
    and exclusions, the firewall, User Account Control, SELinux, the audit
    policy);
  * read or set secrets (passwords, saved Wi-Fi passwords, BitLocker
    recovery passwords, stored credentials, private keys);
  * clear or remove logs;
  * change disks, partitions or the boot configuration;
  * install operating system updates or change the update policy, which is
    the patching engine's work (ADR-0030);
  * restart or shut down, outside the *Power and restart* category;
  * make web requests, outside the *Network* scripts that test a
    connection.

  The checks are tripwires, not a review: a script ships after a person has
  read all of it and it has run on a real computer the way the agent runs
  it (as SYSTEM or root, with no user signed in). Each script has test
  cases (`testdata/cases`) that say how it is run on a test computer and
  which exit codes are right there, and `scripts/dev/script-library/` runs
  them: on a Windows computer as a scheduled task of SYSTEM, started as the
  agent starts PowerShell, and in Debian and Rocky Linux containers that
  run systemd. The rules for authors are in
  [Writing scripts for the built-in library](../../development/script-library.md).
* **In an installation a built-in script is a script.** At start the server
  writes the library to the `scripts` table at the shared level
  (`builtin_key` is the script's key, `category` its category; migration
  00121). It is listed, starred, run, scheduled and audited like any
  other, and appears in the same places. Nothing new was built for running
  it.
* **A built-in script cannot be edited or deleted.** Whoever wants it
  different duplicates it and edits the copy, which is then theirs and is
  never touched by an upgrade. Duplicate is offered on every script, not
  only on built-in ones.
* **Upgrades replace, by key.** A script's key (`win.disk.space-check`)
  never changes and is never reused. At start the server inserts scripts
  whose key is new, updates those whose text or description changed and
  removes those the library no longer has. The row keeps its id, so
  favorites and schedules that point at a built-in script keep working
  across upgrades; run history keeps its own copy of what ran.
* **A scheduled task follows its built-in script.** A task pins the text
  of its script as it was when the task was saved, and refuses to run a
  text that changed since. When an upgrade changes a built-in script, the
  tasks that were in step with it are pinned to the new text in the same
  transaction, and the audit record of the sync counts them. A built-in
  script's text is reviewed and released with EasyRMM, and upgrading is
  the administrator's decision to take it; a check that silently stops
  running after an upgrade would be the worse failure. A task that was
  already out of step is left as it was.
* **Names may repeat across platforms.** "Disk space check" exists for
  Windows and for Linux. The name's uniqueness therefore no longer covers
  built-in scripts; the console shows the platform and filters by it, and
  the right-click *Run script* menu already offers only what fits the
  device.
* **Categories are a fixed list**, the same for built-in scripts and for
  an installation's own, which may carry one too.

## Consequences
* A new installation starts with a library, and every installation has the
  same one for a given release.
* A fix to a built-in script reaches every installation with the next
  upgrade, and only then.
* An installation cannot change or hide a built-in script. Who may run
  scripts at all is decided by roles, as before.
* The library is a commitment: its keys are permanent, each script has to
  be kept working on the Windows and Linux versions the agent supports,
  and a new script costs a review and a test on a real computer.
* Scripts for server roles and for Active Directory can only be proven on
  computers that have the role. Which scripts were run where is recorded
  with the release that first ships them.

## Alternatives considered
* **Seed the scripts once as ordinary, editable rows.** Simple, but then no
  fix ever reaches an installation, and nobody can tell an edited script
  from the shipped one.
* **Fetch a community repository at run time.** It keeps the server small
  and the library fresh, and it makes what runs as SYSTEM on customers'
  computers depend on a repository's state at that moment and on internet
  access.
* **A separate table and page for built-in scripts.** Everything that takes
  a script (favorites, schedules, the right-click menu, the run dialog)
  would have needed a second path, and the same thing would have looked
  different in two places.

## Amendment (2026-12-04, accepted by the owner): Install Chocolatey
A real-computer proof on Windows 11 found that the software job's Chocolatey
manager said "Chocolatey is not installed" and that the library could not
install it. Chocolatey's only supported install is its own install script,
downloaded and run, so **Install Chocolatey** (`win.software.chocolatey-install`)
is the one built-in script that runs code from the internet. It is held to
these limits, which the build enforces (`chocolateyInstall` in
`server/internal/scriptlib/rules.go`, and `chocolatey_test.go`):

* the address is fixed in the script, `https://community.chocolatey.org/install.ps1`,
  and is not an argument; the script is fetched over TLS 1.2 into a folder
  that only SYSTEM and Administrators can reach and is removed afterwards;
* it is downloaded to a file and run with `powershell.exe -File`, never as
  text (no `Invoke-Expression`, no `DownloadString`);
* it has a dry run (`-WhatIf`) that checks the address answers and changes
  nothing; where Chocolatey is already installed the script only says which
  version and changes nothing, so it is safe to run again;
* a `ProgramData\chocolatey` folder that holds files but no `choco.exe` is not
  touched.

Every other script is still refused if it makes web requests outside
*Network*; the exception is for that one key.
