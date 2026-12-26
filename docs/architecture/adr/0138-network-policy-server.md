# ADR-0138: Network Policy Server (RADIUS), read only

* Status: Accepted and built (2026-12-26).
* Asked for by the owner: the rest of Active Directory and its server roles. The decisions below are the writer's and
  the owner can overturn them.
* Builds on: [ADR-0073](0073-windows-management-modules.md) (the framework),
  [ADR-0076](0076-server-role-modules.md) (one view per server role).

## Decisions

* **D1 A role module of its own**, `nps`, not part of the Active Directory module. The agent reports the role `nps` on a
  server where the `IAS` service is installed, running or not, so a stopped server can still be read. The view is under
  the device's **Roles** tab.
* **D2 Four reads**: `nps.status` (service, registration in Active Directory, audit, logging), `nps.clients`,
  `nps.policies` (connection request policies, network policies, remote RADIUS server groups) and `nps.events` (the last
  50 events 6272 and 6273 of the Security log).
* **D3 The configuration file is read, not exported.** `netsh nps export` refuses to run without the shared secrets
  (`exportPSK=NO` is not supported on Windows Server 2025), and both it and `Export-NpsConfiguration` write them in clear
  text to a file. `Get-NpsRadiusClient` returns them too and has no counterpart for policies. So the scripts read
  `%SystemRoot%\System32\ias\ias.xml` in memory and take only named values. Nothing is written to disk. The server's
  result types name every field, and a result with any other field, a secret included, is refused.
* **D4 Registration** means the computer is a member of its domain's `RAS and IAS Servers` group (RID 553), asked with
  the computer's own account. Registration in other domains is not shown.
* **D5 Plain words.** The server rewrites stored conditions (`MATCH("NAS-Port-Type=^5$")`) and reason codes into short
  text. An unknown condition is shown as stored; an unknown reason code keeps the event's own text.
* **D6 Permission.** `nps.view`, from Site Administrator up: the decisions name users and their devices.
* **D7 No writes.** NPS policies are evaluated in order and the first match decides, so one wrong edit can lock every
  user out of the VPN or Wi-Fi, or let in people who should not be. Safe writes need an ordered preview, a backup of the
  configuration (which holds the secrets and needs its own protection) and a way back. Possible later steps, each with
  its own decision: add, disable or remove a RADIUS client; enable or disable one policy; register the server; turn the
  audit subcategory on.

## Limits

* Decisions are recorded only while the audit subcategory **Network Policy Server** is on. The view says when it is off.
  On a Windows whose `auditpol` answers in another language the setting reads as unknown.
* The lists are capped (300 clients, 60 network policies, 30 connection request policies, 20 server groups); the view
  says when one was cut.
* No alerts yet.
