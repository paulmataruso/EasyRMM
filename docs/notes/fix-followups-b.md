# fix/followups-b

## Changed (for the changelog)
- Quick Assist: the link page shows each runner's SHA-256 (Windows and Linux, amd64 and arm64) and how to check it. New
  `/qa/<token>/run.sh` fetcher for Linux: downloads the runner, checks its SHA-256, runs it from a private temp folder,
  deletes it. `download?os=...&arch=amd64|arm64` selects the architecture.
- Windows hardening: undo removes registry keys apply created once they are empty (apply records the missing keys;
  records made before this change name none, so their empty keys stay). LSA protection is refused while a kernel
  debugger is enabled (`bcdedit` `debug Yes`), unless `lsa-unaudited` is given.
- Keystore browser test: the device page's escrow records (verified with "Will be replaced", stale, LUKS cannot escrow).
- EasyPatch agent removal on Windows deletes `%ProgramData%\EasyPatch` and the program folder (and any
  `Program Files (x86)\EasyPatch Agent`); only the removal's own msiexec log stays. The install-time Defender script
  uses `%ProgramW6432`.

## Proven
- Go tests for the Quick Assist page and script, the hardening script text (no PowerShell here), .NET tests for the MSI
  text (in the dotnet SDK container). Nothing on a real Windows computer.

## Not done / still to prove on a real Windows machine
- MSI removal leaves nothing (needs a real install and removal on x64 Windows 11; check the (x86) folder is gone and
  find what created it: the MSI is x64, so the cause is unproven).
- Hardening undo removes the empty keys; the debugger refusal on a computer with `bcdedit /debug on`.
- Quick Assist run.sh on a real Linux box with a real link; the arm64 builds served depend on the release holding them.
- Keystore Playwright test not run (no e2e server here); typecheck passes.
- CI's "prlimit step": there is none in the repository (no `prlimit` anywhere, workflows included). The keystore
  daemon sets RLIMIT_CORE itself (`keystored/harden_linux.go`). Nothing to check; if the step was meant, it is not on main.
