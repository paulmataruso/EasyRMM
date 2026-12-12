# feat/ntp-fleet: NTP across the fleet

Branch `feat/ntp-fleet` from origin/main a1281a41 (rc.39). Migration `99960_ntp_fleet.sql` (the integrator renumbers it; ADR-0086's amendment calls it 00220).
ADR: amendment 1 to ADR-0086 (no new number). Operator guide: `docs/operations/time.md`.

## What is built

* **Policies** (`ntpfleet/policies.go`, table `ntp_policies`): organization, site, group, device; most specific enabled one covers a computer; REST at
  `/api/v1/ntp/policies`; `device.configure` at the target; audited.
* **Fleet view and sweep** (`ntpfleet/service.go`): `GET /api/v1/ntp/fleet`, `POST /api/v1/ntp/apply`, `POST /api/v1/ntp/read`, `GET /api/v1/devices/{id}/time`; the
  10-minute sweep with backoff (1 h), three attempts, online computers only, at most 100 jobs per pass. Web: a **Time** tab at organization, site and group
  (`TimeTab.tsx`), a Linux Time tab, and the policy/skew card on both computer tabs.
* **Drift**: `status.ps1` returns `offsetMs`, `stratum` and the domain role; alert kinds `ntp_clock_drift` and `ntp_not_synced` registered through the module-alert
  registry, which now accepts modules without a role (`modules.IsNonRole`).
* **Refused clocks**: `agents.RecordClockSkew`, called from the agent API on a `clock_skew` refusal after the body is read (64 KiB cap, per-device allowance) and only
  for a request signed with the device's key; table `device_clock_skew`; the `clock_skew` alert (no policy, critical) in `monitoring/clockskew.go`; `agent_silent`
  is held back for a device refused in the last 10 minutes.
* **Linux**: job kind `linux_ntp`, `ntpfleet/linuxntp.sh` (chrony, systemd-timesyncd; refuses ntpd and none).
* **Domain guard**: in `set_ntp_server.ps1` (`domain_member`, `confirmDomain`), mirrored in the policy (`allowDomain`) and in the Windows Time tab.

## Departures from the ask

* Drift and not-synced **alerts are Windows only**: the module alert kinds read `windows_module_snapshots`. A Linux computer's offset is in the fleet view and on its tab.
* **The agent's local self-correction was not built.** The server-side record and the specific alert were; an agent must not trust the clock it is trying to correct.
* No default alert policies: the Time tab adds the two with the alert-policy API (GUI only, no host step).
* The sign of the offset is not used anywhere (alerts and text say "away from"); only its size.
* chrony servers are added with `prefer` beside the distribution's pool, not in place of it.
* **`ntp.status` was never scheduled** (the module-snapshot sweep skips modules with no role, so ADR-0086's "hourly" never ran): the NTP sweep now reads every online
  Windows computer an hour after its last report, with or without a policy, and again after it sets something. There is no read button, by the owner's rule: opening a Time
  tab (organization, site, group, or a Linux computer) reads by itself the computers with no report or an old one; the server leaves alone one read in the last two minutes.
* `ntp.set_ntp_server`'s `server` is now validated (host names or IPv4, optional `,0xN` flags, single spaces) before it reaches the registry value.

## Checked against primary sources

* `w32tm /query /status /verbose` on a Windows Server 2025 domain member (HV2, read only): `Phase Offset: -0.0062076s`, `Stratum: 2 (...)`, `Source: <dc> `;
  `Win32_ComputerSystem.DomainRole` was 3. `PdcRoleOwner` was not exercised on a domain controller.
* chrony and timesyncd formats come from their documentation (`chronyc tracking` "System time : N seconds fast/slow of NTP time"; `timedatectl timesync-status`
  "Offset:"); no Linux machine was touched. The script tests use stand-in commands.

## Gates run

`go vet`, `go build`, unit and integration tests of `ntpfleet`, `ntpapi`, `winmod/ntp`, `monitoring`, `agents`, `agentapi`; `shellcheck` on `linuxntp.sh`;
`GOOS=windows go vet ./agent/...`; web `tsc` and the whole `vitest` suite; the new Playwright spec `web/e2e/time-fleet.spec.ts` (two tests, against a real built server;
`console.spec.ts` test 8 fails on this machine because `make build-agents` was not run, which is not this branch). Coverage: new floors for `ntpfleet` (measured 90),
`ntpapi` (89.5) and `winmod/ntp` (97.5); `monitoring`, `agents` and `agentapi` were run with their integration tests but their floors are measured over the whole
repository with `-coverpkg=./...`, which was not run here (the new code in them is covered by the new tests). Not run here: the PowerShell AST and command checks
(no `pwsh`), CI, `TestAgentOfTheReleaseBefore` (needs `make agent-release-before`).

## What the real-machine proof must show

1. **Windows, standalone**: a policy with servers and a zone; the sweep (or Apply now) sets both; the Time tab shows *In step*; `ntp.status` carries `offsetMs`.
2. **Windows domain member** (not the PDC): a policy without the box leaves the servers and sets the zone, state *Needs a decision*; the computer's own *Set NTP server*
   is refused (`domain_member`) without *Set it anyway*; with the box, or on the PDC emulator, it applies. Check `domain.role` and `domain.isPdc` on a domain controller
   (PdcRoleOwner lookup under Windows PowerShell 5.1 and 7).
3. **Linux with chrony and with timesyncd** (Debian 12, Ubuntu 22.04+, one Red Hat family if any): `status` reports the source, stratum and offset in the formats the
   script reads; `apply` writes the file where this version of chrony reads it (`sourcedir` or the conf folder) and the new server shows in `chronyc sources`; timesyncd
   shows it in `timedatectl show-timesync`; a broken restart puts the old file back; a computer with neither is *Needs a decision*.
4. **A clock hours off** (a VM with its time sync off, or a changed time zone and clock): the server answers 401 `clock_skew`, `device_clock_skew` gets rows, **Clock is
   wrong** opens with the right direction and size, no `agent_silent` opens, and the alert resolves ten minutes after the clock is fixed. Check that a request with a bad
   signature leaves no row.
5. **Alerts**: *Add the alert* on the Time tab; drift opens past the threshold and resolves; not-synced opens after its minutes with the Windows Time service stopped; a
   notification rule for *Clock is wrong* delivers.
6. The migration applies and rolls back on a real database with data in `jobs` and `alerts`; the integrator's renumbering keeps the `linux_ntp` job kind in the constraints.
