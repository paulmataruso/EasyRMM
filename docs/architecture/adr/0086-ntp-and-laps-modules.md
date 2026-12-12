# ADR-0086: NTP and LAPS Modules

**Status:** Accepted; implemented (checked 2026-12-03)  
**Date:** 2026-11-27

## Context

Clock skew caused agent_silent alerts across multiple organizations when a
Windows device's UTC clock drifted past the 5-minute `MaxSkew` threshold in
`agentproto.Auth.Fresh`. The root cause was a wrong timezone combined with a
manual clock adjustment that corrupted the underlying UTC, leaving no fleet-wide
tool to inspect or correct NTP configuration.

Separately, MSPs need visibility into LAPS (Local Administrator Password
Solution) state across managed devices: whether Windows LAPS or legacy LAPS is
configured, the admin account's password age, the AD-stored expiry, and the
ability to trigger an immediate rotation.

## Decision

Add two non-role winmod modules, registered alongside BitLocker in
`modules.Known` via a `nonRole` map so they run on any Windows device without
requiring a detected server role or an organization toggle.

### NTP module (`ntp.*`)

| Action | Permission | Scheduled | Changes |
|---|---|---|---|
| `ntp.status` | `device.view` | hourly, 5 min freshness | no |
| `ntp.set_timezone` | `device.configure` | — | yes |
| `ntp.set_ntp_server` | `device.configure` | — | yes |
| `ntp.force_sync` | `device.configure` | — | yes |

`status` reads the system timezone (`Get-TimeZone`), Windows Time service state,
NTP source, last sync, peers and registry config. `set_timezone` validates the
ID against `GetSystemTimeZones()` before calling `Set-TimeZone`. `set_ntp_server`
calls `w32tm /config /manualpeerlist:<server> /syncfromflags:manual /update`.
`force_sync` starts w32time if stopped and calls `w32tm /resync /force`.

### LAPS module (`laps.*`)

| Action | Permission | Scheduled | Changes |
|---|---|---|---|
| `laps.status` | `device.view` | hourly, 5 min freshness | no |
| `laps.reset_password` | `device.configure` | — | yes |

`status` checks both Windows LAPS registry paths
(`HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\LAPS\Config` and
`HKLM:\SOFTWARE\Microsoft\Policies\LAPS`) and legacy LAPS (`AdmPwd.dll`),
the local administrator account state, and the AD password expiry attributes
(`msLAPS-PasswordExpirationTime`, `ms-Mcs-AdmPwdExpirationTime`).

`reset_password` prefers `Reset-LapsPassword` (Server 2022+), falling back to
setting the AD expiration attribute to now and triggering `gpupdate /force`.
Requires a domain-joined computer.

## Consequences

- Fleet-wide NTP visibility prevents the class of outage that caused the
  clock_skew incident.
- LAPS status gives MSPs a single pane for local admin password management
  without logging into each domain controller.
- Both modules follow the existing winmod pattern: embedded scripts, SHA-256
  pins, typed decoders, RBAC permissions.
- No database migration needed; results are stored in the existing
  `winmod_results` table.
- Console UI pages for both modules are deferred to a follow-up.

## Amendment 1 (2026-12-12): the fleet, drift, refused clocks, Linux and the domain guard

The module above is per computer and Windows only. The owner's ask of 2026-11-27 was a module that sets NTP sources, monitors drift and sets time zones across a
fleet, because wrong clocks make the server refuse agents with 401 `clock_skew` and raise false `agent_silent` alerts. This amendment builds the rest. Migration
`00220_ntp_fleet.sql` (built as 99960; the integrator renumbers it).

**Policies.** `ntp_policies` holds one policy per organization, site, group or device: the time servers (up to 8 names or IPv4 addresses), a Windows time zone ID, a
Linux (IANA) time zone name, whether a manual source may be set on domain members, and on or off. The most specific enabled policy covers a computer (device, then
group, then site, then organization); policies do not merge. A field left empty is not managed. Creating, changing and removing one needs `device.configure` at its
scope, is audited (`ntp.policy_create`, `ntp.policy_update`, `ntp.policy_delete`), and the policy a person may read is the one that covers a computer they see.

**Re-applying.** `ntpfleet.Sweep` runs every ten minutes. For each enrolled Windows or Linux computer a policy covers it compares the computer's last reported state
(Windows: the `ntp.status` snapshot, read hourly by the existing sweep; Linux: the last `linux_ntp` report) with the policy, and starts what differs: `ntp.set_timezone`,
`ntp.set_ntp_server`, or one `linux_ntp` apply job. It acts on online computers only, leaves one an hour after an attempt, and stops after three attempts in a row (the
fleet view says "Did not take"). A computer that matches starts its count again; so does a change to the policy. *Apply now* on the Time tab ignores the backoff and the
count, needs `device.configure` on each computer, skips the ones the caller may not configure, and is audited (`ntp.apply`). Every job is the existing job kind with its
own audit row; nothing here runs outside the job system.

**Fleet view.** `GET /api/v1/ntp/fleet` lists, for an organization, site or group, each computer with its state, the policy that covers it and the comparison: in step,
differs, needs a decision (the server will not change it by itself), did not take, no policy, not read yet. The Time tab of an organization, site and group shows it, with
the policy there, *Apply now*, and the two clock alert policies. There is no read button: opening a Time tab reads, by itself, the computers with no report or an old one
(`POST /api/v1/ntp/read`; the server skips a computer read in the last two minutes). A computer's own Time tab (Windows: the existing `NtpTab`; Linux: new)
shows the policy against the computer and, for a refused clock, the skew.

**Drift.** `status.ps1` now also returns the offset from the source in milliseconds (`w32tm /query /status /verbose`, "Phase Offset"; verified on Windows Server 2025 as
`Phase Offset: -0.0062076s`) and the stratum. Only the size of the offset is relied on, never its sign. Two alert kinds are registered for the NTP module through the
module-alert registry: `ntp_clock_drift` (threshold: seconds, 1 to 100) and `ntp_not_synced` (the policy's minutes are the grace: service not running, or following no
source). The registry accepted only modules with a role; modules without one (NTP, BitLocker, LAPS...) are now accepted, and their alerts do not depend on a role. No
default policy is made: the Time tab makes them with the alert-policy API, so notifications follow as for any alert.

**Refused clocks.** The agent API still answers a request outside the five-minute skew with 401 `clock_skew`, before reading the body. It now also reads the body (at most
64 KiB, within the device's request allowance) and, only if the signature verifies with the device's own key, counts the refusal in `device_clock_skew`: refusals, first
and last time, and the skew in seconds (the device's clock minus the server's). A header alone proves nothing, and a device's ID is no secret, so an unverified request
counts for nothing. After an hour without a refusal the next one starts the count again. The evaluator opens one **Clock is wrong** alert (kind `clock_skew`, critical, no
policy, notified like any alert) for a device refused in the last ten minutes, saying how far and which way and what to do, and resolves it ten minutes after the last
refusal. While the device is being refused, `agent_silent` does not open for it. The agent's own local self-correction was not built: the agent cannot fix a clock it must
not trust, and a wrong time zone is the usual cause, which the alert says.

**Linux.** A job of the new kind `linux_ntp` (jobs.KindLinuxNTP) runs `linuxntp.sh` as root: `status` reads the time zone, `timedatectl`'s synchronized flag, the
time service (chrony, systemd-timesyncd or ntpd, whichever is active), its source, stratum and offset, and the servers EasyRMM set; `apply` sets the time zone
(`timedatectl set-timezone`, the name checked against `/usr/share/zoneinfo`) and the servers. EasyRMM sets the sources of chrony and systemd-timesyncd only and installs
nothing: for timesyncd it writes `/etc/systemd/timesyncd.conf.d/easyrmm.conf` (`NTP=`) and restarts the service; for chrony it writes `easyrmm.sources` in the folder named
by `sourcedir` (`server X iburst prefer`), else `easyrmm.conf` in `/etc/chrony/conf.d` or `/etc/chrony.d`, and reloads the sources. The distribution's own pool lines stay
as fallbacks: a source added with `prefer` wins while it answers. If the service does not take the change the old file is put back. On ntpd, or with no time service, the
script refuses (`unsupported_time_service`) and the fleet view says so; a time zone alone is still set. Servers are checked as host names (letters, digits, dots, hyphens), the
zone against a fixed pattern; both are arguments of the script, never part of a command.

**Domain guard.** A computer in a domain takes its time from the domain (NT5DS) and only the PDC emulator is meant to use an outside source. `status.ps1` reports
the domain role (`Win32_ComputerSystem.DomainRole`) and whether the computer is the PDC emulator. `set_ntp_server.ps1` refuses with `domain_member` on a domain member or
domain controller that is not the PDC emulator unless the call carries `confirmDomain: true`, and says why: the guard is in the script, so it holds whatever sends the
action. The computer's Time tab asks for the confirmation in words ("Set it anyway"). A policy sets a source on such computers only when its author ticked *Set the time
servers on domain members and domain controllers too*; otherwise the server leaves their servers alone, still sets their time zone, and the fleet view says "Needs a
decision". The `time-source-configured` hardening rule is unchanged.

**Not done:** Linux has no drift or not-synced alert kind (the kinds read Windows module snapshots); the fleet view shows a Linux computer's offset. The sign of the Windows
offset is not used. The ADR's hourly `ntp.status` was never started: the module-snapshot sweep reads only modules that have a role. The NTP sweep now reads every online Windows
computer whose report is an hour old, whether a policy covers it or not (the alerts judge that reading), so a change shows in the fleet view within the hour unless a Time tab is open (it reads by itself);
the sweep itself reads the state again right after it sets something.
