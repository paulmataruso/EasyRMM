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

## Done

Built and merged, in 1.0.0-rc.12 or before. How each was verified is in
[IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md); each decision record's
status line says which slices are built.

* **Hardening**: Linux check, apply and undo through the API, and the check
  in the console ([ADR-0051](docs/architecture/adr/0051-hardening-linux-computers.md)); Windows
  check, apply and undo (registry, security-policy and SMB settings) and the
  console, with the connectivity guard
  ([ADR-0054](docs/architecture/adr/0054-hardening-windows-computers-and-servers.md)).
* **Updates and certificates**: the self-updater and its console
  ([ADR-0052](docs/architecture/adr/0052-the-host-updater.md)); Let's Encrypt in one step, names
  and moves ([ADR-0055](docs/architecture/adr/0055-lets-encrypt-in-one-step.md)); signed
  settings ([ADR-0058](docs/architecture/adr/0058-signed-settings-that-reach-the-agent.md)); job
  key rotation through the API
  ([ADR-0057](docs/architecture/adr/0057-rotating-the-job-key.md)).
* **The agent**: the live channel ([ADR-0059](docs/architecture/adr/0059-the-agents-websocket-channel.md));
  packages (DEB, RPM, MSI; [ADR-0056](docs/architecture/adr/0056-packages-for-the-agent.md));
  self-recovery and the start watchdog
  ([ADR-0084](docs/architecture/adr/0084-agent-self-recovery.md)); Defender exclusions at
  install, always-current hashes and MeshAgent beside a client's own
  ([ADR-0070](docs/architecture/adr/0070-defender-exclusions-at-install.md),
  [ADR-0071](docs/architecture/adr/0071-our-meshagent-alongside-others.md), PR #121, PR #122);
  one device tree, device moves, agent logs and cross-path recovery
  ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md)).
* **Notifications and records**: the mailer, Microsoft 365 mail and
  notification channels ([ADR-0053](docs/architecture/adr/0053-one-notification-sender.md));
  disk health ([ADR-0065](docs/architecture/adr/0065-hardware-health.md)); the customer record
  and assets ([ADR-0066](docs/architecture/adr/0066-customer-documentation-and-assets.md)); log
  collection, first slices ([ADR-0060](docs/architecture/adr/0060-collecting-logs.md)); the
  new name, first slices ([ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md)).
* **Windows modules** ([ADR-0073](docs/architecture/adr/0073-windows-management-modules.md)):
  Defender, Active Directory, DNS, DHCP, Certificate Services, file shares,
  print server, Windows backup, LAPS, NTP, WinRM, Windows Firewall, the
  registry editor (read-only) and the event viewer (on demand), and Group
  Policy management (read-only settings;
  [ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md)).
* **Compliance and posture**: the control library, CMMC and NIST
  SP 800-171 assessment with SSP, POA&M and OSCAL, HIPAA, indicative GDPR
  and a CIS cross-reference ([ADR-0078](docs/architecture/adr/0078-compliance-engine.md));
  the endpoint security posture score
  ([ADR-0082](docs/architecture/adr/0082-endpoint-security-posture.md)).
* **Other**: Quick Assist ([ADR-0080](docs/architecture/adr/0080-quick-assist.md)); the
  keystore and recovery keys ([ADR-0081](docs/architecture/adr/0081-the-keystore.md)); saved
  RDP credentials ([ADR-0079](docs/architecture/adr/0079-saved-rdp-credentials.md)); PowerShell 7
  ([ADR-0064](docs/architecture/adr/0064-remote-powershell-management.md)); alert suppressions;
  API keys; Linux firewall management; script editor autocomplete; private
  software installers ([ADR-0092](docs/architecture/adr/0092-private-software-installers.md));
  the visual automation engine
  ([ADR-0093](docs/architecture/adr/0093-visual-automation-engine.md)); the remote desktop
  single-monitor fix; the Patching tree scoping a group, site, organization
  or device; patching improvements (PR #100, #102, #103, #112).

## Next up

In this order, roughly:

1. **The script library** (ADR-0094; about 200 scripts, rules and
   runners; in progress on `feat/script-library`, not on main).
2. **A check that both agents are installed.** Installing one agent installs
   both; add the check that finds a computer with only one, and a test of
   the install path.
3. **Automation gaps** ([ADR-0093](docs/architecture/adr/0093-visual-automation-engine.md)):
   device online, offline, added and removed triggers (nothing emits them),
   ticket creation, delays that survive a restart.
4. **Quick Assist**: a faster end and start (measure Allow to a usable
   session), and a second, quicker engine chosen in the console
   ([ADR-0080](docs/architecture/adr/0080-quick-assist.md)).
5. **Engine start-up 500s**: the patching engine answers 500 for a while after
   it starts.
6. **MeshCentral database growth.**
7. **Coverage floors**: raise the packages that fall short of their floors in
   `scripts/ci/check-coverage.sh`; never lower a floor.
8. **Server role module gaps**: each role's depth beyond the first slices
   ([ADR-0076](docs/architecture/adr/0076-server-role-modules.md)).
9. **Renaming, slices 5 to 8**: MeshCentral's move, sign-in and browsers,
   passkeys on the new name, removing the old name; slice 2 (the EasyPatch
   agent's `set-server`) needs a .NET SDK
   ([ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md)).
10. **Linux one-click hardening in the console** (apply and undo; today only
    the API), last ([ADR-0051](docs/architecture/adr/0051-hardening-linux-computers.md)).

Waiting on the owner: **code signing** (on hold; own-certificate signing
needs an ADR, [CODE_SIGNING.md](CODE_SIGNING.md)) and **clearing the CIS and
GDPR packs**.

## After 1.0.0

Not built. Each feature gets its ADR before its code; the plans are
[the feature plan](docs/architecture/feature-plan.md) and
[the MSP feature plan](docs/architecture/feature-plan-msp.md).

1. **A single Repair button** that works out what is down and uses
   whichever agent is still running to fix MeshAgent or the other agent.
   Recovery from either side exists
   ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md)); the one
   button over it does not.
2. **Registry writes and import**
   ([ADR-0067](docs/architecture/adr/0067-remote-registry-editor.md)) and **the event viewer's
   presets, files and clearing** ([ADR-0068](docs/architecture/adr/0068-remote-event-viewer.md)).
3. **Group Policy editing**: Administrative Templates, security settings,
   preferences ([ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md),
   slices 2 to 7). No GPO setting is written today.
4. **More frameworks**: NIST SP 800-53, the Cybersecurity Framework, SOC 2,
   and later PCI DSS, ISO 27001, Essential Eight, Cyber Essentials; Linux and
   network-device baselines. Risky fixes show a warning and need typed
   agreement for each item; every check records its provenance and licence
   ([compliance engine](docs/architecture/requirements/2026-11-24-compliance-engine.md)).
5. **Log collection, the rest**: configuring logging, the other sources,
   forwarding, detections and the Logs page
   ([ADR-0060](docs/architecture/adr/0060-collecting-logs.md), slices 4 to 10).
6. **The console for job key rotation**, the incident drill and guide
   ([ADR-0057](docs/architecture/adr/0057-rotating-the-job-key.md), slices 3 and 4).
7. **Slack and Teams channels**
   ([ADR-0053](docs/architecture/adr/0053-one-notification-sender.md), slice 5); **the audit
   log across restores** ([ADR-0062](docs/architecture/adr/0062-the-audit-log-across-restores.md)).
8. **Hardware health beyond disks** ([ADR-0065](docs/architecture/adr/0065-hardware-health.md),
   slices 2 to 9) and **customer documentation beyond the record**
   ([ADR-0066](docs/architecture/adr/0066-customer-documentation-and-assets.md), slices 3 to 7).
9. **The operator's signed MSI**
   ([ADR-0056](docs/architecture/adr/0056-packages-for-the-agent.md), slice 7) and **Authenticode
   signing** of the Windows agents with a certificate of EasyRMM's own. On
   hold.

Also after 1.0.0:

* **Patching**: giving or taking a tag from many devices at once, forcing a
  restart outside the policy, and removing and holding an update in one
  step.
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

* The Logs tab orders entries from different agents out of time order.
* MeshAgent writes no log, so its side is not visible.
* Recovery diagnostics are not yet in the Logs tab.
* Two CI tests are flaky: the AIDE baseline in the Linux VM tests, and the
  Rocky Linux 8 container check-in.
