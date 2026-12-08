# Log detections

Detections turn what the log collectors read from your computers into alerts
([ADR-0060](../architecture/adr/0060-collecting-logs.md)). They are alert
policies of a kind called **Log detection**, one detection each, from a fixed
list the server ships. There is no rule language; you turn detections on or
off, give them a severity, and for one of them set a count.

Detections only see what is collected. A computer whose collector is off, or
whose source is turned off, raises none of them.

## The detections

Add or change them in **Settings, Alert policies** (shared ones, super
administrators), or on an organization's or site's page (with
`monitoring.manage` there). Choose **Watch for: Log detection**, then a
detection.

| Detection | Matches | Starts |
|---|---|---|
| Log cleared | Windows 1102 (Security), 104 (System) | On, critical |
| Audit policy changed | Windows 4719, auditd `CONFIG_CHANGE` | On, warning |
| Malware found | Defender 1006, 1015, 1116, 1117; ClamAV and Defender for Endpoint on Linux | On, critical |
| Protection turned off | Defender 5001, 5010, 5012 | On, critical |
| Tamper Protection blocked a change | Defender 5013 | On, warning |
| Privileged group changed | 4728, 4732, 4756 adding to Administrators, Domain Admins, Enterprise Admins or Schema Admins; a user added to `sudo` or `wheel` | On, warning |
| Failed sign-ins | 4625, or SSH failures: at least 20 within 10 minutes on one computer | On, warning |
| Sudo refused | `sudo` refusing a command or a user | On, warning |
| Account created | 4720, auditd `ADD_USER`. Not the temporary accounts the agent makes for a Hyper-V console (`EasyRMM-C-` and eight hex digits, made by the SYSTEM logon). | Off |
| Account locked out | 4740 | Off |
| Service installed | 7045, 4697 (software installs do this too) | Off |
| Hyper-V virtual machine crashed | 18560 and 18590 from the Hyper-V Worker log (a reset after a triple fault, a guest fatal error) | Off, warning |

Failed sign-ins is the only one that counts: its policy takes a number of
matches and minutes, 1 to 1,000 and 1 to 1,440. The matches are counted by the
events' own times, so a computer that uploads late still counts where the
sign-ins happened.

## How an alert behaves

* **One alert, counting.** The first match opens an alert; further matches on
  the same computer count into it. It stays open until someone resolves it, or
  until 7 days pass without a match, when it resolves by itself ("No match for
  7 days"). An event is not a condition that clears. After a resolve, the next
  match opens a new alert.
* **Log cleared opens an alert for each clear**, and names who cleared the log
  (the event's account), as the alert always did. A clear made through EasyRMM
  opens its own alert at once ([Alerts](alerts.md#log-cleared)).
* **An alert carries the detection, the computer, the count and the times,
  never an event's contents.** Everyone who sees the computer sees its alerts,
  and notifications leave EasyRMM. Open the computer's **Logs** tab, or the
  [Logs page](logs-page.md), for the events; they need `log.view`.
* **Notifications.** A notification rule can filter on the condition **Log
  detection** and on one or more detections
  ([Notifications](notifications.md)).

## What EasyRMM changed itself opens no alert

A match that EasyRMM explains is kept and shown in the logs with its cause
("Made by EasyRMM: ..."), and opens no alert:

* **Audit policy changed**, when Configure logging changed the audit policy
  or loaded its auditd rules (the agent tells the server each change and its
  time, never a setting's value), or when a hardening run of the `audit` module
  changed auditd's rules on Linux.
* **Protection turned off**, when a hardening apply or undo of the `defender`
  module ran on the computer at that time.

An event within 3 minutes of such a change or run is its. Group Policy applying
audit policy is not recognised yet: those 4719 events alert like any other.

## When the log store is down

The server raises the platform notice **Collected logs are not being stored**
while it cannot reach the log store, and resolves it when the store is back.
Computers keep their logs and send them later; the matches in them are found
then. Nothing else in EasyRMM stops.

## What this does not do yet

* Group Policy's own audit changes are not told apart (above).
* Detections are evaluated once a minute from what has been received. The
  marks of what was handled live in the log store, and the alerts in the main
  database: after restoring only one of the two from a backup, an alert's count
  can be off, and a match may be handled twice (a log cleared never opens its
  alert twice).
* The alerts of forwarding and quotas (`logs.forwarding_failing`,
  `logs.quota_reached`) belong to the slices that build forwarding and
  organizations' quotas.
