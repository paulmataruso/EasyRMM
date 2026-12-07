# Roadmap

What is left before 1.0.0, and what comes after it. What works today, and
how it was verified, is in [IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md).

## Before 1.0.0

Release candidates run on real deployments with real computers. 1.0.0
follows when these have been run there, or fixed:

**Run on real computers**

* Install a Windows update through EasyRMM. The Windows test machines so
  far had nothing missing, so install jobs completed without installing
  anything. Then restarts with someone signed in, removing an update, and
  "Restart all that need it" on an organization and a site.
* RDP sessions against a Windows device ([ADR-0026](docs/architecture/adr/0026-rdp-sessions.md)).
* A physical security key and a platform passkey (Windows Hello, iCloud
  Keychain) ([ADR-0032](docs/architecture/adr/0032-webauthn-passkeys.md)).
  A password manager's passkey (Bitwarden) works on a real deployment, as
  the second factor and for sign-in without a password.
* Authentik on a real deployment (`setup.sh --with-authentik`,
  [ADR-0044](docs/architecture/adr/0044-authentik-when-chosen.md)).
* Patching alerts and monthly reports through a real mail server and webhook.
* The winget and Chocolatey software scripts on Windows
  ([ADR-0028](docs/architecture/adr/0028-software-deployment.md)), with the
  [hand test](docs/development/windows-software-hand-test.md).
* On Windows: the rollback of an agent update that crashes, a `cmd` script's
  time-out ending its child processes, ARM64, and removing a device from
  the console ([ADR-0050](docs/architecture/adr/0050-removing-a-device.md)):
  the uninstaller started outside the agent's service, and whether
  MeshCentral can uninstall the MeshAgent the agent runs as a service.
* A Windows agent signed with an operator's certificate from a public
  certificate authority ([ADR-0049](docs/architecture/adr/0049-operators-sign-windows-agents.md)):
  uploaded, installed and updated to on real Windows computers, and what
  Windows and Defender show for it.
* Enrollment with approval and the EasyPatch agent's dnf install on more
  Linux distributions (Debian, Ubuntu, Rocky Linux, Fedora).
* Importing a standalone EasyPatch on a real server with a DNS move, and
  with a Windows agent. The import is tested only from 1.10.0 with a Linux
  agent; 1.4 to 1.9 are accepted but untested.
* On the test domain: the Group Policy and server-role change paths through
  an agent (AppLocker, delegation and the nested preference types on a GPO a
  client applies, the domain controller fixes of compliance), and with a
  second domain controller: replication, a read-only controller, the choice
  of controller and DHCP failover.
* Hardware: a RAID controller read through StorCLI or PERCCLI, a management
  controller over Redfish (iDRAC, iLO), `nvme-cli`'s self-test, `chkdsk` of a
  volume with problems and the memory test's events
  ([ADR-0065](docs/architecture/adr/0065-hardware-health.md),
  [ADR-0098](docs/architecture/adr/0098-redfish-management-controller-reader.md)).
* The host watchdog's reboot of a host whose disk went read-only, and its
  `pg_amcheck` on a real deployment
  ([ADR-0097](docs/architecture/adr/0097-the-host-watchdog.md)); `setup.sh
  --upgrade` refusing a jump over a required release.
* On Windows: the posture facts the agent collects (Secure Boot, TPM,
  accounts), the compliance guard rules and renames through the agent,
  BitLocker with a TPM and a PIN, a Windows Backup or File History event, and
  a sign-in with a shared saved RDP credential.
* Hyper-V management ([ADR-0099](docs/architecture/adr/0099-hyper-v-management.md)),
  first slice: the console's overview, VM list, detail, Tasks and lifecycle
  actions on the real test host (the Server 2025 Hyper-V host on the test
  domain), with a guest that runs an operating system: shut down and restart
  through the Shutdown service, and a VM that is busy.

## Done

Built and merged, in 1.0.0-rc.33 or before. How each was verified is in
[IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md); each decision record's
status line says which slices are built.

* **Install the EasyRMM agent in a Hyper-V VM** (rc.33, Windows machines): one click from the VM's menu, through PowerShell
  Direct ([ADR-0104](docs/architecture/adr/0104-reaching-a-hyper-v-virtual-machine.md),
  [guide](docs/operations/hyperv-access.md)). The Linux install is not built.
* **Hyper-V console and remote desktop through the host** (rc.27): a VM's console and RDP to a VM's
  address in the browser, through the host agent's relay and a `guacd` container, with the
  permission `hyperv.console`
  ([ADR-0104](docs/architecture/adr/0104-reaching-a-hyper-v-virtual-machine.md),
  [guide](docs/operations/hyperv-access.md)).
* **Firewall rules and the policy wizard** (rc.24 and rc.26): the rule library, editing every
  rule on Windows and Linux (a rule EasyRMM did not add behind a 3-minute revert), and one
  inbound policy for a whole computer with keep or revert
  ([ADR-0101](docs/architecture/adr/0101-firewall-library-editing-and-inbound-policy.md),
  [guide](docs/operations/firewall.md)).
* **Hardening**: Linux and Windows check, apply and undo, in the console and
  through the API, with the connectivity guard; a check of many devices at
  once ([ADR-0051](docs/architecture/adr/0051-hardening-linux-computers.md),
  [ADR-0054](docs/architecture/adr/0054-hardening-windows-computers-and-servers.md)).
* **The host**: the self-updater and its console
  ([ADR-0052](docs/architecture/adr/0052-the-host-updater.md)), with required
  upgrade stops; the host watchdog
  ([ADR-0097](docs/architecture/adr/0097-the-host-watchdog.md)); Let's Encrypt
  in one step ([ADR-0055](docs/architecture/adr/0055-lets-encrypt-in-one-step.md));
  moving to a new name, all of it
  ([ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md)); signed
  settings ([ADR-0058](docs/architecture/adr/0058-signed-settings-that-reach-the-agent.md));
  job key rotation, its console page and incident drill
  ([ADR-0057](docs/architecture/adr/0057-rotating-the-job-key.md)); the audit
  log across restores ([ADR-0062](docs/architecture/adr/0062-the-audit-log-across-restores.md)).
* **The agent**: the live channel ([ADR-0059](docs/architecture/adr/0059-the-agents-websocket-channel.md));
  packages (DEB, RPM, MSI; [ADR-0056](docs/architecture/adr/0056-packages-for-the-agent.md));
  self-recovery and the start watchdog
  ([ADR-0084](docs/architecture/adr/0084-agent-self-recovery.md)); Defender exclusions at
  install, always-current hashes and MeshAgent beside a client's own
  ([ADR-0070](docs/architecture/adr/0070-defender-exclusions-at-install.md),
  [ADR-0071](docs/architecture/adr/0071-our-meshagent-alongside-others.md));
  one device tree, device moves, agent logs, recovery from either agent and
  the one Repair button
  ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md));
  both agents on every device ([ADR-0096](docs/architecture/adr/0096-both-agents-on-every-device.md));
  removing one device or many ([ADR-0050](docs/architecture/adr/0050-removing-a-device.md)).
* **Notifications and records**: the mailer, Microsoft 365 mail and
  notification channels, Slack and Teams
  ([ADR-0053](docs/architecture/adr/0053-one-notification-sender.md));
  hardware health with disks, RAID controllers and management controllers
  over Redfish ([ADR-0065](docs/architecture/adr/0065-hardware-health.md),
  [ADR-0098](docs/architecture/adr/0098-redfish-management-controller-reader.md));
  customer documentation, assets and credentials
  ([ADR-0066](docs/architecture/adr/0066-customer-documentation-and-assets.md));
  log collection (Linux and Windows), forwarding, detections and the Logs page
  ([ADR-0060](docs/architecture/adr/0060-collecting-logs.md)).
* **Windows modules** ([ADR-0073](docs/architecture/adr/0073-windows-management-modules.md)):
  Defender, Active Directory, DNS, DHCP, Certificate Services, file shares,
  print server, Windows backup, LAPS, NTP, WinRM, Windows Firewall, the
  registry editor with writes and import
  ([ADR-0067](docs/architecture/adr/0067-remote-registry-editor.md)), the
  event viewer and event log management
  ([ADR-0068](docs/architecture/adr/0068-remote-event-viewer.md)), and Group
  Policy management and editing: Administrative Templates, security
  settings, preferences, firewall, AppLocker, name resolution and connection
  security rules, delegation and Folder Redirection
  ([ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md)).
* **Compliance and posture**: the control library, CMMC and NIST
  SP 800-171 assessment with SSP, POA&M and OSCAL, HIPAA, NIST 800-53, CSF,
  SOC 2, PCI DSS, ISO 27001, Essential Eight, Cyber Essentials, Linux
  baselines and STIG packs (ANSSI-BP-028 held for review), indicative GDPR
  and a CIS cross-reference; fixes with typed agreement item by item,
  lock-out guards and domain controller fixes; the Compliance and Disks
  reports ([ADR-0078](docs/architecture/adr/0078-compliance-engine.md)); the
  endpoint security posture score
  ([ADR-0082](docs/architecture/adr/0082-endpoint-security-posture.md)).
* **Other**: Quick Assist and its second engine, Direct
  ([ADR-0080](docs/architecture/adr/0080-quick-assist.md),
  [ADR-0095](docs/architecture/adr/0095-quick-assist-remote-engines.md)); the
  keystore and recovery keys, with generated passphrases and partial restores
  ([ADR-0081](docs/architecture/adr/0081-the-keystore.md)); saved RDP
  credentials, personal and shared
  ([ADR-0079](docs/architecture/adr/0079-saved-rdp-credentials.md)); PowerShell 7 and
  jobs that resolve a group or a tag at each run
  ([ADR-0064](docs/architecture/adr/0064-remote-powershell-management.md)); alert
  suppressions; API keys; Linux firewall management; the script editor's
  completion; private software installers
  ([ADR-0092](docs/architecture/adr/0092-private-software-installers.md)); the visual
  automation engine ([ADR-0093](docs/architecture/adr/0093-visual-automation-engine.md));
  the built-in script library of 211 scripts
  ([ADR-0094](docs/architecture/adr/0094-the-built-in-script-library.md)); patching:
  bulk tags, forced restarts outside the policy, remove and hold in one step,
  and the Patching tree scoping a group, site, organization or device.

## Next up

In this order, roughly:

1. **Quick Assist**: the rest of the faster start (the step times in a
   session's Details show where the wait is). The second engine, Direct, is
   built and chosen in the console
   ([ADR-0095](docs/architecture/adr/0095-quick-assist-remote-engines.md));
   it has not run on a real Windows computer used by a person.
2. **Hyper-V management**: the first slice is in rc.20 (overview, VM list and
   detail, Tasks, lifecycle, events; off by default); the failure-safety layer
   (records, journal, runner, holds) is in rc.25. Being built, one area at
   a time: create and import, settings, checkpoints, disks, switches, export
   and move, host settings and health alerts, then ISO
   download, replication and linking a guest VM to its device
   ([ADR-0099](docs/architecture/adr/0099-hyper-v-management.md), Proposed,
   being built).
3. **Coverage floors**: raise the packages that fall short of their floors in
   `scripts/ci/check-coverage.sh`; never lower a floor.
4. **The runs on real computers** listed under *Before 1.0.0*, on the
   vCenter test machines and the test domain.

Waiting on the owner: **code signing** (on hold; own-certificate signing
needs an ADR, [CODE_SIGNING.md](CODE_SIGNING.md)), with the operator's signed
MSI and the compliance packs' manifest key; **clearing the CIS, GDPR, ANSSI,
PCI DSS, ISO 27001, Essential Eight and Cyber Essentials packs** and a second
person's review of SOC 2; the keystore's **Shamir unseal or HSM**.

## After 1.0.0

Not built. Each feature gets its ADR before its code; the plans are
[the feature plan](docs/architecture/feature-plan.md) and
[the MSP feature plan](docs/architecture/feature-plan-msp.md).

1. **Signing**: the operator's signed MSI
   ([ADR-0056](docs/architecture/adr/0056-packages-for-the-agent.md), slice 7),
   Authenticode signing of the Windows agents with a certificate of EasyRMM's
   own, and agents built for an Authenticode variant
   ([ADR-0049](docs/architecture/adr/0049-operators-sign-windows-agents.md)). On hold.
2. **Quick Assist Direct, further**: a relay of its own process, WebRTC and
   H.264, XShm, Wayland
   ([ADR-0095](docs/architecture/adr/0095-quick-assist-remote-engines.md)).
3. **Group Policy, what is left**: Policy-based QoS (the store failed on the
   test controller), bulk modeling, the Control Panel preference type, and
   making a GPO's first preference file of a type or its first redirection
   (the import drops them; made in the Group Policy Management Console today)
   ([ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md)).
4. **Compliance**: PCI DSS sub-requirements as items, after the pack's
   licence review ([ADR-0078](docs/architecture/adr/0078-compliance-engine.md)).
5. **Windows Backup on desktops**: `backup_overdue` and "held until a
   success" need File History's success event, which is not documented
   ([ADR-0077](docs/architecture/adr/0077-windows-backup.md)).
6. **Management controllers**: a warning when a controller's account is not
   read-only ([ADR-0098](docs/architecture/adr/0098-redfish-management-controller-reader.md)).
7. **Needs a decision first**: a repair that enrolls a device again
   ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md),
   against ADR-0096's rule never to enrol again), organization and site
   columns on the agents' device state
   ([ADR-0058](docs/architecture/adr/0058-signed-settings-that-reach-the-agent.md)).

Also after 1.0.0:

* **macOS.** There is no EasyRMM agent for macOS. The EasyPatch agent's
  macOS build is experimental and not released; before it is:
  * enroll a real Mac and run scans, installs, restarts and a self-update end
    to end (CI only installs, scans and uninstalls it);
  * sign and notarize the `.pkg` with an Apple Developer ID;
  * warn signed-in users on screen before a restart, as the Windows tray does;
  * on Apple silicon, macOS updates can be installed only by a volume owner or
    an MDM, so the agent fails them with `macos_owner_required`; this will
    probably stay a documented limit.

## Known issues

None open.
