# fix-collector-folder-access

## What was wrong
rc.22 on a real Windows machine: the `easyrmm-collect` service (account `NT SERVICE\easyrmm-collect`) never
started. The Service Control Manager logged event 7000 "Access is denied" every minute. The agent's program folder,
`C:\Program Files\EasyRMM\Agent`, is protected for SYSTEM and Administrators only, so the virtual account could not
execute `easyrmm-agent.exe collect --windows-service`. CI missed it because its test ran the program from a folder
that did not have that list.

## What changed (for the changelog)
- New `host.ProtectProgram(dir, readers...)`: the same protected list as `host.Protect`, plus one entry per reader
  SID with read and execute only (`0x1200a9`), inherited, so a program replaced by an update carries it. No write,
  no delete, no change of the list. With no readers it is `host.Protect`.
- The collector supervisor gives the entry before it installs the service and takes it back when it removes the
  service (if the program folder is still there).
- `putProgram` (install, enroll, update, repair-install and the watchdog's repair all go through it) now protects
  the folder with `ProtectProgram` and keeps the collector's entry while the service is installed. Nothing else
  resets this folder's list, and no integrity check looks at it. Should anything reset it, the supervisor puts it
  back as soon as the service is not running (it re-runs the install every minute then).
- The folder holds only the agent program (state, key and the recovery copy are under ProgramData, which the
  collector cannot reach).

## Why not narrower
A file-level entry on `easyrmm-agent.exe` alone would be narrower, but updates replace the file (a new file is
renamed into place), which drops an explicit entry, and traverse on the folder is needed as well. An inherited
entry on the folder survives updates. The program is the public agent build, so reading it reveals nothing.

## Proof
- Unit tests: `TestProtectProgramGivesTheCollectorReadAndExecuteOnly` (Windows only), and the collectwin tests
  for the grant, the take-back, and no install when the grant fails.
- CI: `TestWindowsCollectorServiceOnARealComputer` now protects the program folder with `host.ProtectProgram`
  (the production list; it checks that no Users or Everyone entry is there), requires the service to run, checks
  the collector's entry is read and execute, and that it is gone after removal. Without the fix the service stays
  stopped and the test fails.
- Not proven on a real machine here: .74 was not changed; the fix ships in a release.

## agent-restart `reason`
The console's restart dialog (`web/src/pages/devices/restartAgent.tsx`) sends only `confirm` and has no reason
box, so nothing to fix. The 422 in the proof run came from a hand-made request. Left as is.
