# Remote access: when it is down, and getting it back

A device's remote sessions need its **MeshAgent** connected to MeshCentral.
When the device's EasyRMM agent checks in but MeshAgent is not connected,
the console says why and offers a repair
([ADR-0069](../architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md),
Part R, slice R1). The remote access alerts are in [Alerts](alerts.md#remote-access-policies).

## Why remote access is not connected

The EasyRMM agent reports MeshAgent's state with each heartbeat; the device
page and the alert say the first of these that applies:

| Reason | What it means |
|---|---|
| MeshAgent is not installed | Its program or settings are missing on the device |
| Installed but not running | Its service (a systemd unit or a Windows service), or the process the agent supervises, is not running |
| Settings for another server | The MeshCentral host in its settings (`meshagent.msh`) is not the one EasyRMM hands out for the device's site |
| Its node is in another site's group | MeshCentral lists the node the agent reported in another site's device group; EasyRMM does not link it |
| Running but not connected | Everything is as it should be on the device, and MeshCentral does not see it connected; the page says since when |
| Not known | The device runs an EasyRMM agent that does not report MeshAgent's state yet; updating the agent adds it |

The page also shows the host in the settings and the last error the agent
read (a failed start, restart or repair). The agent never sends a secret
with it; texts are cut at 300 characters.

## Restart agent

**Restart agent…** (on the device page and in a device's row menu in the tree, on
Windows and Linux computers with an EasyRMM agent) restarts a healthy agent. It
needs `device.edit` at the computer's site, asks you to type the computer's name,
and is recorded in the audit log as `device.agent_restart`. The agent asks the
computer's service manager to restart it five seconds later (a one-shot systemd
timer on Linux; a one-shot scheduled task running as SYSTEM on Windows, which
removes itself afterwards), so the restart does not depend on the agent staying
alive to do it. The computer itself is not restarted. A script that runs then is
cut short. The agent writes "the agent restarted as the console asked and is
running again" to its log once it is up. It is refused while the agent is
updating, and for an agent too old to do it (update it first). If Windows fails
to start the service again, the start watchdog starts it within five minutes
([ADR-0084](../architecture/adr/0084-agent-self-recovery.md)).

## The Repair button

One **Repair** button on the device page (and **Repair** in a device's row menu in the tree, the same on every section) (ADR-0069, amended 2026-11-26) replaces the three that were here. Before it asks, it says what will happen. The server works out which of the EasyRMM agent, MeshAgent and the EasyPatch agent is down and has a running agent repair it: the EasyRMM agent repairs MeshAgent and the EasyPatch agent; where the EasyRMM agent is down and the EasyPatch agent runs, the EasyPatch agent repairs the EasyRMM agent first (press Repair again for what waits). Where no agent that can repair is running, it says so and asks you to reinstall the EasyRMM agent. After you press Repair, the dialog stays open and shows each step and its result; the device page shows them too. The sections below describe each repair.

## Reconnect remote access

The Repair button (`device.edit` on the device) starts, while the EasyRMM agent checks in and MeshAgent is not connected, a **repair** of
MeshAgent that the EasyRMM agent carries out, in two steps:

1. **Restart MeshAgent**: its service, or the child process the agent
   supervises.
2. **Put MeshAgent back**, if MeshCentral still does not see it connected
   2 minutes after the restart (or the restart failed): the agent stops
   MeshAgent, writes its program and settings again from the copies the
   server signs, and starts it. The node identity (`meshagent.db`) is not
   touched, so the node ID and keys stay. A download that fails leaves what
   is on the device alone.

The agent only does what its own code names for a step; the server's signed
instruction names a target and a step, never a command. It takes the
instruction with its next heartbeat (within a minute), and the page shows
each step and its outcome. One repair runs per device at a time, and a
repair that is not taken by the agent in 15 minutes, or runs longer than an
hour, ends as failed. Nothing is repaired on a device being removed.

Each request and each end is in the audit log (*Asked to reconnect remote access*,
*Repair ended*).

## Saved RDP credentials, and the shared one

Besides a computer's own credential, described here, an organization, a site and a device group keep **saved accounts**,
several each, on the organization's or site's **Credentials** tab (a group's are on its **Remote access** tab). When any
account applies to a computer, the console asks which one before an RDP session starts in the browser, or lets you type
one. See [Choosing the account](hyperv-credentials.md#choosing-the-account).

A technician can save a Remote Desktop login for a Windows computer, for
themselves only, from the **Saved credential** button on the RDP page. They sign
in with it by choosing it; the password is never shown again, to anyone. Saving
and the first use in a session ask for a second factor, and every use is in the
audit log.

An organization can also allow **one shared credential per computer**, which
every technician there can sign in with and nobody can read. It is off until an
organization administrator turns it on under **Organizations → (the
organization) → Remote access** (a second factor is asked). Then a site
administrator saves it from the same dialog, under *Shared by your
organization*. Where a person has their own credential and a shared one, their
own is chosen first. Turning the switch off keeps the shared credentials and
stops their use at once. A shared credential nobody has used for 180 days is
flagged in that dialog; it is never deleted for you. Moving a computer to
another organization deletes all its saved credentials.

After you rotate `EASYRMM_SECRET_KEY`, the server seals the saved passwords
again under the new key within the hour, so the old key can then be removed
from `EASYRMM_SECRET_KEYS_PREVIOUS`.

## Repair patching agent

With the Repair button, for those who hold `device.edit`, while the EasyRMM agent
checks in and the device's EasyPatch agent is linked to it and silent, has the EasyRMM agent repair the EasyPatch agent **in
place, keeping its enrollment**, in two steps:

1. **Restart the EasyPatch agent's service** (the `EasyPatchAgent` Windows
   service, the `easypatch-agent` systemd unit).
2. **Put its program and service back**, if the EasyPatch agent has not
   checked in with the patching engine after the restart (the engine's
   view, read every 5 minutes, so the wait is 7 minutes), or at once where
   its service is gone. The agent downloads a package from the engine and
   checks its size and SHA-256 against the signed instruction. Then:
   * **The version installed is offered**: it is reinstalled over the agent
     (`msiexec /fa` on Windows, `apt-get install --reinstall` or `dnf
     reinstall` on Linux).
   * **The program is gone, or the engine no longer hosts its version**
     (each release of the engine carries its own version's packages only,
     so this is every device whose EasyPatch agent stopped before it
     updated, and one whose update was cut short by a restart of the
     computer): the engine's version is installed (`msiexec /i` with the
     engine's address, `apt-get install`, `dnf install`). An older version
     than the one installed is never put in.

   No enrollment token is sent, and nothing enrolls: the agent runs with
   the identity it kept on the device, so the engine sees the same
   endpoint. Where that identity is gone too, the repair ends as failed and
   says so: install the EasyPatch agent on the device again. An EasyRMM
   agent older than 1.0.0-rc.9 only reinstalls the version installed; the
   repair says so where that is not enough, and works once that agent has
   updated itself.

Nothing is repaired for a device with no EasyPatch agent linked, in an
organization where patching is off, or being removed. Each request and each
end is audited, as for remote access.

## Automatic repairs

Unless an organization turns them off (**Repair agents automatically** in
the organization's *Edit*, with `org.manage`; on by default), EasyRMM starts
the repair itself when a condition has held for a while, as the server has
seen it:

| Condition | Seen for | Steps |
|---|---|---|
| The EasyRMM agent checks in, supervises MeshAgent here, MeshCentral has a group for the site, and MeshAgent is not connected | 10 minutes | Restart; reinstall after 20 more minutes |
| The EasyRMM agent checks in, the EasyPatch agent is linked, and the engine has not heard from it for 10 minutes | 30 minutes | Restart; reinstall after 30 more minutes |

* An **attempt** is one repair: the first step, then the second if the
  target is still broken after the wait. At most **one attempt** per target
  per device in **6 hours** and **3 in a rolling day**.
* The EasyPatch agent's check-in time comes from the engine every 5
  minutes, with one list call per engine organization. Nothing about the
  EasyPatch agents is judged while the engine does not answer, or for 15
  minutes after it does again; for MeshAgent, while EasyRMM's connection to
  MeshCentral is down or younger than 15 minutes. The clocks of the
  conditions start over meanwhile, so an outage never repairs every device.
* Never for a device being removed (its removal asked for, its EasyPatch
  agent being removed or opted out), for a target the device is not meant
  to have, or for an organization that turned automatic repairs off; a
  repair that runs when it is turned off stops without an alert.
* An attempt that ends with the target still broken raises one **Repair
  failed** warning on the device, with the last step's diagnostics, and its
  card lists the repairs tried. The alert resolves when the target is back,
  or by hand like any alert, and a later failed attempt updates it.
* The engine's own check-in interval is not read: an organization that
  sets it longer than 5 minutes is still waited on for 30 minutes before
  an attempt.

The EasyPatch agent repairing the EasyRMM agent is described below
([Repair the EasyRMM agent through patching](#repair-the-easyrmm-agent-through-patching)).

## The recovery copy

So that the EasyRMM agent can be put back when its program or service is
gone, a running agent keeps a copy of its own program in the `recovery`
folder of its state directory (`%ProgramData%\EasyRMM\Agent\recovery` on
Windows, `/var/lib/easyrmm-agent/recovery` on Linux), readable and writable
only by SYSTEM and Administrators (root on Linux), and checked with the rest
of that folder when the agent starts. It is written only after an update
has reached the server, never while a new build is on probation, from the
build that is running, and deleted first when the agent is removed.

`easyrmm-agent repair-install`, run as administrator or root, puts the
agent back in place on a machine that is enrolled: its program in the
program directory, its service registered as the installer registers it,
and started. The enrollment is not touched. Run from the recovery copy, it
needs no download.

## Repair the EasyRMM agent through patching

When the EasyRMM agent stops checking in but the EasyPatch agent still does,
the EasyPatch agent can put it back
([ADR-0069](../architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md)).
It needs the device's organization to be patched and its EasyPatch agent
linked, and an EasyPatch agent of a version that declares the
`repair-companion` capability (the engine sends it nothing otherwise and
says so).

* **By hand**: the **Repair** button on the device page
  (with `patch.manage` for this repair), while the EasyRMM agent is not checking in and the
  EasyPatch agent was heard from in the last 10 minutes. The page shows the
  steps: *Restart the EasyRMM agent*, then, if it is still silent 2
  minutes after, *Put the EasyRMM agent back from its recovery copy*.
* **Automatically**: when the EasyRMM agent has been silent while the
  EasyPatch agent checked in, for 15 minutes, EasyRMM restarts the agent
  through patching and, 30 minutes later if it is still silent, repairs it.
  The limits, the exclusions (a device being removed, patching off, an
  organization that turned automatic repairs off, an outage of the engine)
  and the **Repair failed** warning are those of
  [Automatic repairs](#automatic-repairs). When the agent is back and MeshAgent
  is still not connected, the rule for MeshAgent starts over.

The EasyPatch agent refuses to repair, and says why in the step, when:

1. the update marker (`update.json`) is in the agent's state folder: an update
   is in progress or on probation;
2. the recovery copy, or a folder above it, is a link or a reparse point, the
   copy is not owned by the system (or root), or anyone but SYSTEM,
   Administrators or root can change the copy or the folder it is in (above
   that, whoever can replace what lies below);
3. the copy's SHA-256 is not the one EasyRMM recorded for the build the device
   runs (the EasyRMM agent reports it with each heartbeat); or
4. the copy's own `repair-install` fails.

Only then is the copy's `easyrmm-agent repair-install` run; the EasyPatch agent
defines no service itself. MeshAgent is restarted through patching only
(its settings are signed by EasyRMM, so the EasyRMM agent is repaired first and
then repairs MeshAgent). Each step returns the newest 500 lines of the log of
the agent it acted on, redacted, which EasyRMM keeps with the repair for 14
days.

## MeshCentral's database size

MeshCentral keeps its data in files under `meshcentral/data` (device records
in `meshcentral.db`, history in `meshcentral-events.db`, `-power.db` and
`-stats.db`). They are append-only: a changed record is written again in full,
and the files are compacted when MeshCentral starts and once a day. EasyRMM
bounds them with no step from you:

* **History expires early.** EasyRMM's generated `config.json` sets `dbExpire`:
  events 7 days, power events 2 days, server statistics 1 day (MeshCentral's
  defaults are 20, 10 and 30 days). EasyRMM keeps its own audit log and alerts
  and does not read these records.
* **A repeating signed-in users list is de-duplicated.** MeshCentral rewrites a
  device's whole record each time its agent reports who is signed in. A
  MeshAgent on a Linux host reported a list that grew by one entry on every
  report (24,000 entries, 0.7 MB a write), which grew the database by about
  20 MB a minute. The MeshCentral container's start script makes MeshCentral
  remove repeated names from a list of more than 50 entries and ignore a list of more than 500 different names.

An upgrade rewrites `config.json` and MeshCentral restarts by itself. On that
start MeshCentral compacts its files (only the latest copy of each record is
kept) and drops history older than the new limits, so an existing database
shrinks without compaction or deletion by hand.
