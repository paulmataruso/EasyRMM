# pkg-msi: ADR-0056 slice 6, the MSI

No migration (90731 to 90739 unused).

## Changelog lines

- Added: the `easyrmm-agent` MSI for x64 and ARM64, built with WiX 5.0.2 (`scripts/release/build-msi.sh`, `packaging/msi/`) on a Windows runner. It carries the agent byte for byte at `%ProgramFiles%\EasyRMM\Package\easyrmm-agent.exe`, creates `Enrollment\` for SYSTEM and Administrators only, and runs `install --package msi` (rolled back by `uninstall --package msi --rollback`); `msiexec /x` runs `uninstall --package msi`. Public properties `SERVERURL`, `TOKEN` (hidden) and `CACERT` are written to `Enrollment\install.conf` through unregistered INI components, never to the registry or a command line. Upgrade code `DA28A5EF-C528-4A43-9375-59DF190A02E2`.
- Added: the server serves `easyrmm-agent-<version>-{x64,arm64}.msi` found in its agent directory at `/api/agent/v1/download/<file>` and lists them in `SHA256SUMS` and `GET /api/v1/agent-downloads` (`packages`, kind `msi`).
- Added: Add devices shows the `msiexec` install lines for Windows, with Intune and Group Policy notes.

## Not verified here (no Windows, no .NET in this environment)

- The WiX sources were not compiled and no ICE validation ran. First CI run on `windows-2025` may need fixes (unregistered key-path-less INI components, `PermissionEx` in core, `NativeMachine` launch conditions, ARM64 `InstallerPlatform`).
- `check-msi.ps1` (MsiHiddenProperties lists TOKEN, WriteIniValues template omits the value, platform) is untested.
- No install, upgrade, repair, rollback or `msiexec /x` test on a real Windows machine yet.

## Deviations and follow-ups

- Property names and paths follow ADR-0056 (`SERVERURL`, `TOKEN`, `CACERT`, `...\EasyRMM\Package`) and `agent/host`, not the brief's `EASYRMM_*` names.
- Release workflow job (windows-2025: `agents.sh`, then `build-msi.sh`, upload, add to `SHA256SUMS` and the attestation) is not added; `release.yml` belongs to the integrator.
- Add devices hides the MSI lines on an address that uses the server's own certificate authority (the download would not be trusted); `CACERT` is supported by the MSI.
- Operator-signed MSI (ADR-0056 signing) and the build-checks for the unsigned MSI's table are later slices.
