# Tamper protection (Windows)

For company-owned Windows laptops, an organization can switch on **tamper
protection** in its Agent settings. The design is
[ADR-0116](../architecture/adr/0116-windows-agent-tamper-protection.md). It
stops a standard user, and slows an administrator, from removing the agent;
it never hides the agent's running process or its services, and the MeshAgent
tray icon stays under the hidden-icons overflow.

## What it does on the laptop

* The `EasyRMMAgent` and MeshAgent services get a protected access list:
  SYSTEM has full control, Administrators can only read. `sc stop`,
  `sc delete`, `net stop` and Services.msc answer "access denied". The agent
  runs as SYSTEM, so updates, the watchdog and repair keep working.
* The agent is hidden from Programs & Features (Windows' own
  `SystemComponent` flag; the MSI sets it too when installed with `TAMPER=1`).
* The agent checks all of this every few minutes. Whatever was undone by hand
  (start type, a stopped or deleted service, an opened access list, the
  Programs & Features flag) is put back and reported to the console as an
  **Agent tampering** alert, with the account that acted when the Security log
  (events 4674, 4798) says who.

An administrator who takes ownership of a service can still undo this; the
agent puts it back and reports it. Nothing here resists re-imaging the disk
or a kernel-mode attacker.

## Uninstalling with the organization's code

The code is the organization's uninstall password (Agent settings, shown after
a second factor). It is checked offline on the laptop.

* Command line, as administrator:
  `easyrmm-agent uninstall --code <code>`
* Installer: `msiexec /x {ProductCode} UNINSTALLCODE=<code>` (the code must not
  contain a double quote). Find the product code with
  `Get-ItemProperty HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\* | ? DisplayName -eq 'EasyRMM Agent'`.

Without a correct code the removal stops and the attempt is reported
(`uninstall_blocked`). Removing a device from the console is not affected: the
console's own instruction, signed by the server, uninstalls the agent without
the code.

Upgrades by the MSI do not need the code. Turning protection off in the
console gives the services their normal access list and shows the agent in
Programs & Features again within a few minutes.

## Known limits

* Running `easyrmm-agent install` or `repair-install` by hand from an
  administrator prompt cannot reconfigure a locked service; the service's own
  recovery, the watchdog and the console's repair run as SYSTEM and are fine.
* Service deletion is reported for the agent's service and for MeshAgent once
  it has been seen; a computer that never ran MeshAgent reports nothing for it.
