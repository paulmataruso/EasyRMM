# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.0.0-rc.66] - 2027-01-02

Refines **Instant Support** and the Quick Assist remote-control window (ADR-0145). Ships with patching engine 1.13.58.

### Added
- **Tech-issued codes**: a new mode, in **Settings → General**, where the technician reads the six-digit code to the caller instead of the other way round. The caller opens the support app, waits, and types the code you give them from the console.
- The Quick Assist remote screen now opens in **its own window** by default, with an option to open it in a new browser tab instead.
- The remote-support app on the caller's computer is now **dark by default**, matches the EasyRMM theme, and follows your branding. **Settings → Branding** gains an app theme (dark or light), an accent colour, and the text of the red "being controlled" bar, which accepts variables such as `%technician%`, `%user%` and `%computer%`.

### Changed
- The public **Instant Support** page now asks only for a **first and last name** — no company, phone or "what do you need help with" — and its header is a simple, brandable template that shows the EasyRMM logo by default.
- The remote screen now **resizes with its window and follows the caller's screen resolution** as it changes, and its window matches the MeshAgent remote window instead of the old cramped box.

## [1.0.0-rc.65] - 2027-01-01

Adds **Instant Support**, a standing public support page that break-fix clients open themselves to start a remote session, and completes the console's information-architecture and visual design pass (ADR-0143): work sections follow the Organizations tree, settings sit on their levels, and the look is tightened throughout. Ships with patching engine 1.13.57.

### Added
- **Instant Support**: a standing, branded public page (at `/support`) that a break-fix client opens to start a remote-support session themselves, over the existing Quick Assist engine — the same small, install-nothing download. Requests from the page belong to no customer organization; they appear in a **Requests** group on the Quick Assist page for any technician who works Quick Assist to accept. Off until an administrator turns it on in **Settings → General**.

### Changed
- **Scheduled**, **Automations** and **Software** now show the Organizations tree. Choosing an organization, site or group narrows the list where you are, instead of leaving the section or ignoring the choice. Where a list cannot be narrowed that far (a group's scheduled tasks are its site's; workflows and packages belong to an organization), the page says in one line what it is showing. **Automations** always shows which organization each workflow belongs to.
- **Quick Assist** opens on **All organizations**, with each request's and link's organization shown, instead of silently choosing the first one. Choose an organization to make a link.
- **Logging** now honours a chosen device group: it shows the logs of the group's computers. A group of more than 200 computers shows its site, and says so.
- Maintenance windows have a tab of their own, **Maintenance windows**, on each organization (every site's windows) and each site (that site's). They are no longer on an organization's **Notifications** tab, and **Settings → Notifications** no longer lists them.
- Software policies and the list of what installs at check-in are on a new **Software** tab of each organization, site and device group, showing what is set there and what is inherited. A new policy applies to the page you make it on. The **Software** page keeps the catalog and Microsoft Office. Old links to its **Policies** tab go to the level's Software tab, or to the organization list.
- An organization's log retention, mode, daily limits and share of the disk are set on its **Logs** tab. **Settings → Log settings** keeps the platform's values, the disk and what each organization uses, with a link to each organization's tab.
- The **Remote access** tab of an organization and a site says which session wallpaper design its computers show, with a link to change it in Settings.

### Fixed
- **Patching** at a site or device group showed the whole organization's jobs and alerts, and counted them on the Overview, while a note said they were the site's. **Jobs**, **Alerts** and those counts now show only the devices of the site or group you chose. Alerts about an organization as a whole, such as updates on hold, show when you choose the organization, and the Alerts tab says so.
- The patching engine counts **Updates** only for a whole site or organization; at a group that tab now says exactly that.
- A device name on **Patching → Devices** opens its patching page without leaving Patching. The page of an organization, site or group links to its patching settings for people who may change them.

## [1.0.0-rc.64] - 2027-01-01

Fixes **Leftovers** failing to open on a host that has an export on a share that no longer answers. Ships with patching engine 1.13.56.

### Fixed
- Hyper-V: **Leftovers** could fail to open on a host that had an export on a share that no longer answers. What is on a share that was removed, or on a computer that does not answer, is now left out of the list without waiting for it. What is on another computer's share is listed as recorded, without reading the share.

## [1.0.0-rc.63] - 2026-12-31

A virtual machine can now be renamed from its menu, and a finished export can be deleted from Leftovers once you no longer need it. Also fixes Leftovers listing one folder more than once, finished tasks that kept showing outputs as planned, and a cluster switch refusal that pointed to the wrong tool. Ships with patching engine 1.13.55.

### Added
- Hyper-V: **Rename…** in a virtual machine's menu (list, right-click and details). Only the virtual machine is renamed,
  not its folders or files. It was possible before only as the Name field of **Settings**. A rename is now refused while
  a Hyper-V operation is open on the machine.
- Hyper-V: a finished export is listed in **Leftovers** and can be deleted there when you no longer need it. Only what the export wrote is deleted, and nothing a virtual machine uses. An export on a share, or one made before this version, is listed but not deleted from the console.

### Fixed
- Hyper-V: **Leftovers** listed one folder once for each operation that left it. Each path is now listed once, says how many operations left it, and one delete settles them all.
- Hyper-V: a finished share export or import could keep showing its export folder, planned virtual machine or new virtual machine as "planned". A finished operation now shows what each of them really is.
- Hyper-V: a switch refusal on a cluster node told you to use Failover Cluster Manager, which does not manage virtual switches. It now says to use Hyper-V Manager on each node.

## [1.0.0-rc.62] - 2026-12-31

A clustered virtual machine can now be stopped, and its adapter's network switch changed, from the console. Also fixes what the first console moves on a real failover cluster found: a storage move back to a folder it had left, empty folders left behind by a canceled move, Move on a stopped role, and Leftovers on a cluster. Ships with patching engine 1.13.54.

### Added
- A clustered virtual machine can be stopped from the console: shut down the guest, save it, or turn it off. The
  cluster does not start it again until Start role (ADR-0115).
- The network switch of a clustered virtual machine's adapter can be changed in the console, when every node of the
  cluster has a switch of that name. The cluster's copy of the configuration is refreshed, so a failover keeps it.

### Fixed
- Hyper-V: moving a virtual machine's storage back to a folder it was moved out of is no longer refused as "not empty". A storage move now accepts a folder that holds only empty folders, as Hyper-V leaves behind, and nothing is deleted.
- Hyper-V: a move between two hosts that is released, canceled or rolled back now removes every empty folder the destination made for it, including a parent folder it had to create, not only the virtual machine's own. A folder that was there before stays.
- Hyper-V: moving a clustered virtual machine's role that is stopped as a whole now always says so and what to do, instead of asking you to keep the dialog open until its TPM is read, which could never succeed. The Move dialogs say it before anything is started.
- Hyper-V: **Leftovers** no longer says "No virtual machine uses it" about a folder a virtual machine is kept in, on any node of its cluster. What a finished operation left and a virtual machine uses is not listed, and files on a cluster shared volume are not called unused.

## [1.0.0-rc.61] - 2026-12-30

Fixes a Hyper-V fault left by rc.59's fix: a change stuck open from rc.58 still did not close on a host with a long operation history, and kept blocking Hyper-V changes there. It now closes by itself. The Hyper-V scripts sent to a host are also about half the size. Ships with patching engine 1.13.53.

### Changed
- Hyper-V: the scripts sent to a host for moves, exports and imports are about half the size, so they stay well under the job size limit.

### Fixed
- Hyper-V: a change refused before it started, left open by an earlier release, now also closes on a host with a long operation history. Before, it closed only when the host's whole history fit in one answer, so on a busy host it stayed open and blocked Hyper-V changes there.

## [1.0.0-rc.60] - 2026-12-30

Fixes from the first test of clustered virtual machines on a real two-node failover cluster. Ships with patching engine 1.13.52.

### Added
- Hyper-V: a virtual machine's network adapter has a **Protected network** setting in **Change**, also on a clustered virtual machine, where it is the only adapter setting EasyRMM changes.
- Hyper-V: an organization that refuses unencrypted migration traffic can now live migrate a clustered virtual machine when both nodes send memory over SMB and require SMB encryption. A quick migration stays refused for it.

### Fixed
- Hyper-V: **Start** on a clustered virtual machine that does not come online is now a failure that says why, instead of success.
- Hyper-V: a live migration the cluster would refuse because a protected network is on an internal or private switch, or on an external switch whose network card has no link, is now refused before it starts, naming the adapter and switch. A move that fails anyway shows the reason the cluster logged, sooner.
- Hyper-V: moving a role that was stopped as a whole (not merely turned off) is now refused with what to do, instead of "the virtual machine was not found".
- Hyper-V: a clustered move is no longer finished while the migration is still going, and nothing is moved while a node of the cluster is being drained.

## [1.0.0-rc.59] - 2026-12-29

Fixes a Hyper-V fault from rc.58: a change the host refused before starting anything could stay open for good and block every later Hyper-V change on that host. Such a change is now closed as not started, and one already stuck closes by itself. Ships with patching engine 1.13.51.

### Fixed
- Hyper-V: a change that the host refused before starting anything (for example an export to a folder that does not exist) no longer stays open. Before, some refusals left the operation shown as "unknown", with an alert, and every later Hyper-V change on that host was refused. An operation already stuck this way is now settled as not started the next time the host is read, and its alert is resolved.

## [1.0.0-rc.58] - 2026-12-29

Follow-ups from proving Hyper-V moves on real hosts: a host can be stopped from receiving replicas from the console, missing folders can be made when exporting, importing or creating a share, a move whose send never starts is released by itself after an hour, and deleting or cleaning up a machine no longer leaves its empty folders or an import's old configuration files behind. Ships with patching engine 1.13.50.

### Added
- Hyper-V: a host that was allowed to receive replicas can now be stopped from receiving them, with **Stop receiving replicas** in the host's Replication section. It undoes what EasyRMM set up; for replication that EasyRMM did not set up it asks for a confirmation and only turns the replication server off. It refuses while the host still holds replica virtual machines, naming them.
- "Create this folder": when exporting a virtual machine or a checkpoint, importing with a copy, or creating a file share is refused because the folder is missing, you can now have it made. Only the missing folders are made, never in Windows, Program Files or ProgramData, and a Hyper-V operation that does not succeed removes them again if they are empty.

### Fixed
- Hyper-V: Leftovers can now delete the staging folder a failed export leaves behind. Before, deleting it reported "failed" because of the empty folders inside it.
- Hyper-V: importing a copy with a new ID no longer leaves the exported machine's configuration and guest state files in the new machine's folder. Deleting the machine with its files, and Leftovers, also find those left by earlier imports that are still recorded.
- Hyper-V: a prepared destination of a move that never starts is now released by itself after an hour, so it no longer holds restarts and blocks Hyper-V work on both computers until someone cancels the move.
- Hyper-V: a change refused because a Hyper-V operation is still open on the computer now says so with its own error code (`hyperv_operation_open`), instead of the code of a device change that is not yet kept.
- Hyper-V: a finished or released operation now shows its steps as they ended. Before, it could keep steps shown as pending or running, or say that a host still waited and held restarts, or that a virtual machine was off when it was running.
- Hyper-V: Leftovers no longer offers to delete what the delete would refuse. It says that not every host has been read yet, the server reads those hosts by itself, and the items become deletable.
- Hyper-V: deleting a virtual machine with its files after a disk move or a move of its configuration now removes the empty folders it leaves. Only empty folders that are the machine's own are removed, never a drive root, a default folder or a folder holding anything.
- Hyper-V: removing an old copy, deleting a replica virtual machine and deleting from Leftovers also remove the machine's own folders when they are left empty.
- Hyper-V: completing and rolling back a failover are now in the audit log of both computers.

## [1.0.0-rc.57] - 2026-12-27

Alerts become a historical log: nothing removes them on a timer any more, a removed or moved device's alerts stay
with the organization they were raised for, and deleting an organization deletes its alerts with it. The Alerts page
shows Live and History, and the device lists show a count beside a device with active alerts. Hyper-V: a move to
another host, a guardian copy and a cluster move no longer stop at their second half; an imported virtual machine
keeps its files in the folder it was imported from; long work on a managed computer no longer runs at low priority.

Ships with patching engine 1.13.49.

### Added
- The Alerts page has a **History** section under the live alerts: every resolved alert with when it opened and resolved, how long it lasted and how it ended, filtered like the live list. Choosing a device shows its current and past alerts.
- The device lists show a small count beside a device with active alerts, red when one is critical; it opens that device's alerts.

### Changed
- Alerts are now kept for good, as a historical log. They are no longer removed after 90 days (`EASYRMM_ALERT_RETENTION` is ignored and the server warns when it is set), and removing a device or moving it to another organization no longer deletes its alerts: they stay, under the name it had, with the organization they were raised for. Deleting an organization deletes its alerts with it. Alerts already removed cannot be brought back.

### Fixed
- Hyper-V: moving a virtual machine to another host, copying a guardian to another host and moving a clustered machine to another node were refused when the move's second half started ("A Hyper-V operation ... is still open on this computer"), because the device-change check counted the move's own first half. It no longer does; anything else open on either host still refuses.
- Hyper-V: an imported virtual machine now keeps its configuration, checkpoints and paging file in the folder you imported it from, or copied it into. Before, the configuration went to the computer's default virtual machine folder, and the other two kept the paths of the computer it was exported from. A machine imported by an earlier version stays where it is; **Move storage** puts it in the folder you want.
- Hyper-V and other long work on a managed computer is no longer run at low priority, and checking a downloaded DVD image reads the file in large blocks. In a test with a 4 GB file, the check took 19 minutes before and under 1 minute now.

## [1.0.0-rc.56] - 2026-12-27

Hyper-V wave 3: a virtual machine moves to another Hyper-V host of the same organization, running or off, with its disks,
once that host is allowed, for a set time, to receive from this one (a host's new Migration card). A virtual TPM can be opened on
another host, by letting that host's guardian in or by copying this host's guardian to it, and Replica refuses a host
that could not open the TPM. A virtual machine can be exported to and imported from a share. A replica can fail over when
its primary is down, behind three checks and a typed confirmation, with an alert while two copies run. A failover
cluster's node moves a clustered virtual machine to another node or its storage to a cluster shared volume. Settings,
Session wallpaper: the built-in design can be edited into your own copy.

Ships with patching engine 1.13.48.

### Added

- Hyper-V failover clusters: the Cluster section of a node can move a clustered virtual machine to another node (live or quick migration, with Cancel for a live migration until the handover), move its storage to a folder on a cluster shared volume, and start an offline or failed role. A move is refused during a Cluster-Aware Updating run, to a node without the EasyRMM agent, and while the organization refuses unencrypted migration traffic. This has not yet been run on a real cluster.
- Hyper-V: **Move to another host...** in a virtual machine's menu moves it, running, saved or off, with its disks to another Hyper-V host of the same organization and domain. The wizard checks both hosts first (migration on with Kerberos, trust between them, encryption, free space, each network adapter's switch by name, the virtual TPM, open consoles, replication, and Hyper-V's own check) and keeps Move off, with the reason, until all pass. A running virtual machine keeps running on its host until the last moment; **Cancel** is offered until Hyper-V hands it over, and if anything fails before then it stays where it was. Both hosts show the move in Tasks as a pair ("Paired with HV2: receive web-01"); if the browser closes, the waiting host offers **Move now** and **Cancel the move**. The empty folders a move leaves are listed in Leftovers.
- Hyper-V live migration settings: a host's Overview has a **Migration** card. An organization administrator or anyone who manages Hyper-V can turn live migration on (Kerberos; TCP/IP, compression or SMB; how many at once; which network; optionally require SMB encryption), and EasyRMM opens the firewall rules a move needs. Turning it off puts the host's earlier settings back.
- Hyper-V host trust: from the same card an organization administrator can let another Hyper-V host of the same domain send virtual machines to this one, for 1 to 24 hours. The host itself takes the other computer's account out of Hyper-V Administrators when the time is up, waits while a Hyper-V operation is still running, and the grant, the request to end it and the expiry are in the audit log of both hosts.
- Hyper-V: a virtual machine's Settings view has a **Security** card that shows which hosts can open its virtual TPM and warns when only this host can. **Let another host open it** (needs the right to manage trust between hosts) adds the other host's guardian, its public part only, to the virtual machine's key protector, with the virtual machine off; no private key leaves either host. Roll back in Tasks puts the old key protector back byte for byte until the virtual machine starts again (ADR-0115 section 8).
- Hyper-V: a host's Overview has a **Guardians** card that lists the guardians that open its virtual machines' TPMs. **Copy to another host** (needs the right to manage trust between hosts) gives another Hyper-V host of the organization a copy of one of this host's guardians with its keys, so that it can open every TPM that guardian protects: for a virtual machine that cannot be turned off for Let another host open it, and for the nodes of a cluster (the Security card offers it there too). The other host makes a one-time key, this host sends the guardian encrypted to it, and the other host adds it so that its keys cannot be exported again and deletes the one-time key; no key reaches the server or the browser, and each step is audited on both hosts with the certificates' thumbprints. A copy that fails half way is canceled, and Tasks offers **Cancel the copy** while one waits. **Remove** takes away a guardian EasyRMM added, and is refused while a virtual machine names it.
- Hyper-V Replica: **Fail over, the primary is down...** runs a replica when its primary host is gone, from the latest recovery point or an older one. It is refused unless the primary's agent has been silent for 10 minutes, the primary does not take a read the server sends it, the replica is replicating and this host can open the virtual machine's TPM, and you type `SPLIT-BRAIN <name>`. **Complete the failover** makes it final; **Roll back the failover** turns the copy off and discards what it wrote. If the old primary comes back and runs its copy too, the critical alert **Hyper-V split brain** is raised on both hosts. From there you turn that copy off and **Remove the old copy** (its disks stay, in Leftovers), and then reverse the replication to protect the virtual machine again. Nothing is turned off or removed for you.
- Hyper-V: Replica refuses to start replicating, to fail over, or to switch over to a host that could not open the virtual machine's TPM, and the Replica dialogs say so before you confirm. Hyper-V's own check does not catch this, and the move would fail partway.
- Hyper-V: a virtual machine can be exported to a folder on a share (Export, then "A share on another computer"), and
  another Hyper-V host can import it with a copy (Import, then "A share, with a copy"). The computer that serves the
  share must belong to the same organization and you must manage Hyper-V on it. The Hyper-V host reaches the share
  with its own computer account, which needs rights on the share and on the folder. Every file's size and SHA-256 are
  written with the export and checked after the copy, and each disk is checked before anything is registered. Both
  steps can be rolled back. The connection to the share must be encrypted unless the organization allows unencrypted
  Hyper-V traffic.

### Changed

- Settings, Session wallpaper: the built-in design has an Edit button. Editing it makes your own copy, since the built-in
  always stays as it is, and the copy can take its place for every organization without a design of its own in the
  same step.

## [1.0.0-rc.55] - 2026-12-26

A domain controller's Directory tab lists its sections down the left and gains the Recycle Bin, organizational units,
computer accounts (with a domain trust check and repair), password and lockout policies, account reports, Sites and
Services, trusts, domain controller roles, managed service accounts and SYSVOL replication. New role views show AD FS,
NPS, AD LDS and AD RMS. An organization or site can keep an Active Directory account that directory changes are made
with. Remote desktop asks which saved account to sign in with, a job's page shows the script's output, Back takes the
page along with the menu, a chosen computer's Scripts page has a Run a script card, every page has a search box
(Ctrl+K, Cmd+K or "/"), and Settings has Session wallpaper: a visual editor for the picture a computer shows during a
remote session, with a design per organization.

Ships with patching engine 1.13.47.

### Added

- Domain controller roles: a domain controller's **Directory** view shows who holds the Schema, Domain naming, PDC emulator, RID and Infrastructure master roles and whether each holder answers, and **Move roles** transfers them to another controller. Seizing a role is not offered.
- Service accounts on a domain controller's Directory view: see group managed service accounts, create one, change which computers and groups may use it and its service principal names, delete it, and create the forest's KDS root key if there is none. Passwords are never read.
- SYSVOL replication on a domain controller's Directory view: whether the move to DFS Replication is finished, each controller's SYSVOL and NETLOGON shares, replication state, last event and files waiting as far as they can be read, and **Resume replication** for a controller paused after an unexpected shutdown.
- AD FS health: a federation server gets an **AD FS** section on its Roles tab with the farm, its certificates and when they expire, relying party trusts and their health, and recent warnings and errors. It only reads. Site Administrators and up (`adfs.view`).
- Network Policy Server (RADIUS): a server with the role gets an **NPS** view under **Roles** with its state, RADIUS clients, connection request and network policies in processing order with their conditions in plain words, remote server groups, logging settings and the last 50 access decisions with the reason each denied one was refused. Read only; shared secrets are never read out. Site Administrators and up (`nps.view`).
- AD LDS: on a computer with the role, the **Roles** tab has an **AD LDS** view that lists each instance with its service state, ports, folders and sizes, application partitions, replicas and SSL certificate expiry. It only reads. Needs the updated agent. Site Administrators and up (`adlds.view`).
- AD RMS status on a server with the role (Roles tab): whether a cluster is set up and healthy, its addresses, database, licensor certificate and end date, application pool, services and recent errors. It only reads. Site Administrators and up (`adrms.view`).
- Remote desktop accounts on the Credentials page: an organization's and a site's **Credentials** tab has a **Remote desktop accounts** card and a **Hyper-V host accounts** card. A level can now keep several accounts, yours and shared ones, with a default, and each shows when it was last used.
- An Active Directory account on an organization's and a site's Credentials tab: a domain user name and password, set once with your second factor and sealed in the keystore. Changes in a domain controller's Directory view are then made as that account, so the directory's own log names it. A Windows Backup to a network share and an agent install into a domain-joined Hyper-V machine can use it instead of asking you to type one. A test button has a domain controller check the name and password.
- Scripts, with a computer chosen: a Run a script card lists the scripts for that computer, favourites first and then by category, narrowed by typing, with a Run button on each. The run it starts appears in the history below with its output open. It takes the place of the library table on that view.
- Search in the top bar of every page (Ctrl+K, Cmd+K or "/"): devices (also by serial number and IP address), organizations, sites, scripts, jobs, alerts, documentation, credential names, contacts, assets, users and settings, each only for those who may see it. "/" no longer focuses a list's own filter box.
- Session wallpaper designs under Settings: a visual editor for the picture computers show during a remote session
  (your own text with the computer's facts, logos, a wallpaper and overlay), and a design per organization. Agents
  from this release draw it (ADR-0142).
- **Active Directory Recycle Bin** on a domain controller's Directory tab: see whether it is on, turn it on (forest-wide and for good, confirmed with the forest's name), list and search deleted users, groups, computers and organizational units, and restore one to where it was or to another unit.
- Active Directory: organizational units can be created, renamed, moved, described, protected and deleted from a domain controller's Directory view, which also shows what is inside each one and the group policies linked to it. Only an empty unit is deleted.
- Active Directory computer accounts: see one computer's details (including whether LAPS holds a password for it), enable, move, reset or delete it, and follow the link to its device. A Windows computer's page has Domain trust, which tests the computer's trust with its domain and repairs it with the Active Directory account. Domain controllers and protected computers are only shown.
- A domain controller's Directory view has Password policies: the domain's password and lockout policy, and the
  policies for certain users and groups, which can be created, changed, applied, removed and deleted. A user's
  details say which policy counts for them. A Group Policy that also sets the domain's policy is named, because it
  puts its own values back.
- Active Directory reports on a domain controller's Directory view: users and computers that stopped signing in, never signed in, password never expires or not required, disabled, expiring soon, empty groups, locked out now and recent lockouts with the computer they came from. Unlock, reset, enable and disable are on each row, and every report exports as CSV.
- A domain controller's Directory view has a Sites section (Active Directory Sites and Services): sites with their controllers and subnets, and site links. Create, rename and delete sites, create, move and delete subnets, and change a link's cost, interval and sites. Each change applies to the whole forest, asks you to confirm your sign-in and is audited with what it was before.
- A domain controller's Directory view has a Trusts section: the domain's trusts with their type, direction and protection, and a Verify button that checks that a controller of the partner can be found and that the secure channel works. Trusts are not created or changed there.

### Changed

- Starting remote desktop in the browser (a computer's, or a virtual machine's) now asks which saved account to sign in with, or to type one, instead of using one without asking. Using a saved account still needs your passkey or authenticator code. A Hyper-V console stays one click unless there is more than one account to choose between.
- Saved accounts are edited on the Credentials tab; the Remote access tab of an organization or a site keeps its settings and points there. A device group's accounts stay on its Remote access tab.

### Fixed

- A job's page now shows the script's output. With one device it is on the page as it opens; with several, the arrow beside a device opens that device's output. Before, the page only offered it as a download.
- Back now returns the page together with the navigation. The sidebar's Back goes up one level (from a computer's page to the section's list, from there to the Dashboard and the main menu) instead of changing only the sidebar. The browser's Back returns from a chosen row in the tree, a tab or section, an open record, a documentation page and an edit form, and does not step through what was typed in a search box.

## [1.0.0-rc.54] - 2026-12-26

Organization and site pages list their sections down the left and open on an Overview of summary figures and a
grid of cards. Settings has a Server log for super administrators, the audit log shows people's actions first, and
an import from TacticalRMM says plainly that nothing is installed until computers are moved.

Ships with patching engine 1.13.46.

### Added

- An organization's and a site's Overview begin with a row of figures: devices online and offline, active alerts, how much is patched, the compliance score, failing backups and warranties ending. Each links to its detail, and one you may not see or whose feature is not set up is not shown.
- New cards on both Overviews: Needs attention (the worst active alerts, with their actions), Devices (by platform, and the agents to update), Patching, Warranties, and on the organization's page Compliance.
- Settings, Server log (super administrators): what the EasyRMM server itself logged, in the console, so that
  finding out why something did nothing no longer needs a shell on the host. Warnings and errors stand out, routine
  web requests are hidden unless asked for, and one request's lines can be shown together. Lines are kept 14 days.
  Passwords and tokens are removed from the copy the console shows.

### Changed

- The cards of an organization's and a site's Overview fill the width in one, two or three columns, instead of one tall column on the right with empty space beside it. Sites, device groups and contacts run the full width above them.
- An organization's, a site's and a device group's sections (Overview, Contacts, Assets and the rest) are listed down a column on the left, as a device's are, instead of in a row across the top that had to be scrolled sideways. On a narrow window a picker takes the column's place.

### Fixed

- A failed agent install on Windows removes the Defender exclusions it added even when Defender is away for a
  moment, as while its service restarts for an update: the install script tries again for up to a minute.
- **Audit log: people's actions are easy to find again.** EasyRMM's own automatic reads made up most of the log and
  pushed what people did many pages down. The page now has a **Who** filter (People, Agents, EasyRMM itself, Everyone)
  and shows **People** unless you choose otherwise; the dashboard's recent activity shows people's actions too. Nothing
  was removed from the log.
- **Import from TacticalRMM no longer looks finished after Import.** The result now says that nothing is installed yet,
  that the computers are listed as waiting, and puts **Choose computers to move** first.
- Borders that took the text colour (near-white lines in dark mode) on Quick Assist, the Defender panels, Hyper-V
  replication, CA backups, Windows modules and other pages now use the theme's line colour; some backgrounds, the
  storage bar's track and a few hover highlights that showed nothing now show.

## [1.0.0-rc.53] - 2026-12-24

Import from TacticalRMM by computer as well as by site: open a TacticalRMM site, tick the computers you want, and
choose the EasyRMM site each one goes to.

Ships with patching engine 1.13.45.

### Added

- Import from TacticalRMM: tick single computers under a site and choose the EasyRMM site each goes to, as well as
  whole sites.

## [1.0.0-rc.52] - 2026-12-24

Import from TacticalRMM: bring its clients, sites and computers into any organization and site, and move computers to
EasyRMM through TacticalRMM's Run Script. Files kept with a device, a device page header that fits any window, clearer
Hyper-V access names, moving a device to another organization fixed when its asset record has documentation, and a new
Authentik invitation link that works at once.

Ships with patching engine 1.13.44.

### Added

- **Files kept with a device.** The device page's **Documentation** tab has **Files for this device** below its pages:
  upload, download, new version and the trash, with the same permissions, limits and storage quota as other files. They
  follow the device to another site, and are deleted with it or when it moves to another organization, as its pages are.
- **Import from TacticalRMM**, under **Settings**. A super administrator connects with a TacticalRMM
  API key, ticks the sites to bring over and sees a preview: which organizations and sites are made or joined, and each
  computer sorted into can move, already in EasyRMM, stays on TacticalRMM (macOS, older or 32-bit Windows), offline, or
  needs a look. Each TacticalRMM site can go to any existing site of any organization, or to a new site in the
  organization you choose. The import makes the organizations and sites and lists the computers as expected; they become devices
  only when EasyRMM's agent enrolls. **Move computers** has TacticalRMM run EasyRMM's own installer on the computers
  you choose, four at a time, with a deployment token per site that expires within a day. TacticalRMM's agent is never
  removed and the key is never stored. The pages show each computer's outcome and output, let you confirm a match, and
  warn of computers TacticalRMM still patches.

### Changed

- Device page: the header's actions stay on one line at any width. As space shrinks the management ones become icons,
  then one **More actions** menu, then **Remove** joins it and the remote buttons become icons. **Remove** is red. **Mesh Remote Desktop**, **RDP**, **Terminal** and **Files** all offer the same ways to open: a new
  window, a new tab or this tab. The **Certificate trust** card shows only when something needs attention.
- Hyper-V: a virtual machine's ways in are now named **Hyper-V VM Console** and **Hyper-V Guest RDP**, and their Remote Desktop
  app versions **Hyper-V VM Console (.RDP File)** and **Hyper-V Guest RDP (.RDP File)**. The console reaches the virtual
  machine through the Hyper-V host, even with no network in it; Guest RDP signs in to the virtual machine's own Remote
  Desktop over its network.

### Fixed

- **Moving a device to another organization** no longer fails when its asset record has files, custom fields, links to
  pages or credentials, or an address in the network documentation. What the old organization wrote about the record
  is deleted, as the device's own pages and files are, and the move dialog now says so. The pages, credentials and
  addresses stay with the old organization.
- Authentik: an invitation from `setup.sh --new-invitation` is made within seconds even when Authentik's worker has
  marked EasyRMM's sign-in blueprint as failed. Before, the link could be refused as not found for five minutes or more.

## [1.0.0-rc.51] - 2026-12-23

Get help from the tray, monthly device counts for billing, more of Hyper-V (storage moves, the cluster view, Replica
suspend and resume, recovering a stopped failover), and Hyper-V Roll back and Delete leftovers working again.

Ships with patching engine 1.13.43.

### Added

- Hyper-V: the groundwork for moving a virtual machine between two hosts (no move is offered yet). The server now knows
  a move as two linked operations, one on each host, keeps both hosts from restarting while it runs, and afterwards
  says where the virtual machine is. When it cannot tell, it raises **Hyper-V move unresolved** on both hosts, and a
  linked guest follows its virtual machine to the new host.
- A new permission, **hyperv.trust**, for Org Admins and Super Admins only. It will guard the trust between two Hyper-V
  hosts that moves need; nothing uses it yet.
- Hyper-V: **Move storage** can move a virtual machine's **Configuration only**, leaving its disks where they are, and a drive's menu has **Move disk...** to move one disk to another folder, for example to a faster volume. The machine can keep running.
- Hyper-V: a **Cluster** section on a failover cluster node shows the cluster's nodes, virtual machine roles and shared volumes, and which nodes EasyRMM manages. It only reads.
- A "Monthly device counts" report for billing: for each organization or site and month, how many devices were enrolled and
  how many checked in, split into workstations, servers and operating systems, with CSV download and a monthly email.
  Devices you remove later stay counted, and a device moved to another organization counts only in the one it ends the month
  in. Counting starts with this upgrade: earlier months read "Not recorded".
- **Get help.** A person at a Windows computer can ask for help from the EasyPatch tray icon: what is wrong, and a
  screenshot if they choose to add one. Requests arrive on the new **Help requests** page, where you take, note and close
  them, and can be told to you by the existing notification rules (the message carries a link, not the person's words).
  **Connect** asks the person to Allow before the remote desktop opens, and offers **Connect without asking** if no answer
  comes. It is off until you turn it on under an organization's **Agent settings**, and is for workstations unless you
  include servers. Linux and macOS do not have it yet.
- A notification rule about notices can now be narrowed to the kinds of notice you choose.
- Hyper-V Replica: **Suspend**, **Resume** (also after a replication error, which had no way on before) and **Resynchronize** in a virtual machine's Replication view, and a list of a replica's recovery points.
- Hyper-V: a planned failover that stops half way through the switch-over now has one **Recover** button in Tasks. It rolls the switch-over back and cancels the failover on the primary.

### Changed

- The organization setting for Hyper-V Replica traffic is now **Allow unencrypted Hyper-V replica and migration
  traffic**: it will also decide whether a virtual machine may be moved between hosts over an unencrypted network.

### Fixed

- Hyper-V: **Roll back** of an interrupted operation and **Delete leftovers** always refused with "The server did not
  send the list of virtual machines". They now work, and Resume, Roll back, Close, Release hold and Cancel are checked
  against the server's record of the operation before they reach the host.
- Hyper-V Tasks offered an operation's actions by the wrong permissions: Resume and Cancel to anyone who may operate
  virtual machines, and Roll back to anyone who may manage them, so the server refused them, while Release the hold
  needed more than the server asks. Each now needs the permission the server checks: Cancel, Resume and Release the
  hold `hyperv.manage`; Roll back and Close `hyperv.destroy`.
- An operation that involves two hosts is listed on both. Resume, Roll back, Cancel, Close and Release the hold from the
  other host's page were sent to that host, which has no record of it; they now go to the host that keeps it.
- Hyper-V Replica: **Remove the replication** and **Test the replica** were refused by the server from the web console. Both work now.
- Hyper-V Replica: the empty replica left behind when turning on replication was rolled back can now be removed.

## [1.0.0-rc.50] - 2026-12-23

Warranty and operating-system lifecycle, your own installers completed, a faster Quick Assist start, Remote Desktop app
reconnects, and upgrades from the console working again.

Ships with patching engine 1.13.42.

### Added

- Quick Assist shows **Connect** on a session's row as soon as the computer is ready for remote control, and opens the
  remote desktop directly.
- A session's **Details** also show when the user clicked Allow, when the remote-control program's download began and
  when Connect appeared, so a slow start can be found.
- `scripts/measure-quickassist.py` runs sessions against a test server and prints how long each step took.
- Warranty dates arrive by themselves. Enter your Dell or Lenovo warranty API credentials under Settings, Warranty, and
  EasyRMM looks up each of those computers by serial number about once a month. Windows computers also report what Lenovo
  Commercial Vantage or Dell Command | Monitor has written on them. A date you enter by hand always wins, and the asset
  record says where each date came from. HP offers no service EasyRMM may use, so HP dates are entered by hand.
- Operating system end of support: every Windows, Linux and macOS computer the shipped table covers gets the date its
  release stops receiving security updates, and Settings, Warranty shows how old the table is.
- Two new alerts, on by default for every organization: "Warranty ending" (30 days before) and "Operating system support
  ending" (60 days before). Expect them on first upgrade for computers already past support; change or turn them off under
  Alert policies.
- A "Warranty and lifecycle" report with filters, CSV download and scheduled email.

### Changed

- Quick Assist starts faster after you accept: the user's computer hears of it at once instead of at its next check.
- **Your own installers, completed.** Uploaded packages can now be `.msix` as well as `.msi`, `.exe`, `.deb` and `.rpm`; take your own silent-install arguments, an uninstall command for `.exe` and an "installed when" rule (program name, file or registry key); show who signed a Windows installer; can be deployed from the Software page to devices, a site or a device group, now or at a set time, with a per-computer result; resume a broken download; and are stored once per file. A package in use by a policy, scheduled task or running job can no longer be deleted.
- Every change is now tested by installing the last release and upgrading it to the new build from the web console,
  with a connected agent, so a release whose console upgrade does not work is caught before it ships.

### Fixed

- Re-linking a computer's MeshAgent (for example after it was enrolled again) could, rarely, collide with the MeshCentral device sync and fail that check-in or sync pass. The two now take turns.
- Hyper-V: after going back to a checkpoint, the checkpoint tree and the virtual machine page could keep showing "Now" under the old checkpoint. They now show the applied one.
- A Quick Assist computer could stay "not connected" for up to five minutes although its remote-control program had
  connected.
- The first Quick Assist session of an organization could end up without remote control, because its remote-access
  group did not exist yet when the program was downloaded.
- Upgrading with the host updater works again, from the console and with `easyrmm-updater upgrade`. Since the release
  manifests began naming a required upgrade stop, every updater refused every new release as **Not verified** ("the
  manifest's upgradeFrom … is not a version the updater installs"). Nothing to do on the host: the updater you have
  installs releases from this one on. Earlier releases stay refused.
- **Settings → Updates** on a fresh install no longer says the host updater is not installed. Until the updater had
  attempted an upgrade, the page offered neither **Check now** nor **Upgrade**, so a new installation could not be
  upgraded from the console. A fresh install of 1.0.0-rc.49 or earlier still needs its first upgrade run on the host
  (`sudo easyrmm-updater upgrade`); from then on the console works.
- **Settings, Keystore, Recovery keys after a restore** now also lists encrypted volumes that have no recovery key kept at
  all, for example a key made after the restored backup was taken. Before, such a volume was simply not shown. Computers
  with a problem are listed first, so a large fleet cannot push one off the list.
- Changing how the keystore's key is protected now opens each newly sealed key before putting it into use. If the new
  protection cannot open it, nothing is changed.
- Undoing the Linux integrity hardening module no longer reports "partly undone" once a day has passed on
  computers where AIDE's own daily check has rewritten its new-database file (seen on Ubuntu 22.04).
  Undo now removes that file.
- A computer that lost power, or whose agent was ended, at the wrong moment of an agent update could be left with no
  agent until the server's repair restored it. The update now keeps a program in place at every moment: the computer
  starts the old build or the new one. The update *to* this version is still carried out by the older agent.
- A dropped connection no longer ends a session in the Remote Desktop app for good: the app reconnects, or you can open the same file again, for 3 minutes after the drop (up to 10 times). Your rights and the computer are checked again each time, and only one connection per file is allowed. Closing the session, or **End**, still spends the file. A console with a temporary account still needs a new file.
- The sessions lists for the Remote Desktop app now show the address each session connected from, and say when it differs from where the file was downloaded.

## [1.0.0-rc.49] - 2026-12-22

A fix for Remote Desktop app sessions through the built-in gateway.

Ships with patching engine 1.13.41.

### Changed

- The RD Gateway writes one log line when a tunnel ends (`rdgw: tunnel ended`), with the reason, any error, the
  WebSocket close status, packet and byte counts and the last write to the client.

### Fixed

- Remote Desktop app sessions through the gateway opened and then dropped in Windows' own client, which logged "Data
  read error" (E_INVALIDARG) on the gateway's data. The gateway sent data in packets of up to 65,535 bytes; it now sends
  at most 4086, the size Windows' client is known to accept. Data from the client is still read up to 65,535.

## [1.0.0-rc.48] - 2026-12-21

A faster first Hyper-V VM console open.

Ships with patching engine 1.13.40.

### Changed

- The first "VM Console" or "RDP" open on a Hyper-V host is faster. The host read it waits for now starts when the
  VM's row menu or detail page is opened, before the click, and the click rides that same read. The read is also
  shorter: it no longer checks the firewall or the listener for port 2179, which was its slowest step and whose
  result nothing used. Reachability is still proven at connect.

### Fixed

- The first "RDP" open on a Hyper-V host could fail with "Stopped after the 20s timeout". A cold read of the VM's
  console facts takes 12-20 s on a real host (it loads the Hyper-V module), and its limit was 20 s, the tightest of the
  module's reads. It now has 60 s, as the module's other reads that load Hyper-V do.

## [1.0.0-rc.47] - 2026-12-21

Remote-access overhaul: one set of labels across every non-Mesh remote path, a fix for .rdp files the Windows
Remote Desktop client called corrupted, and a faster Hyper-V VM console reopen.

Ships with patching engine 1.13.39.

### Changed

- Remote-access labels are now consistent everywhere. The Hyper-V VM menu reads "VM Console", "RDP",
  "VM Console (app)" and "RDP (app)" (the "(app)" entries download a native .rdp for the Windows Remote Desktop
  client), and a device's own native RDP is labelled "RDP". "Mesh" is now reserved for MeshCentral's in-browser
  remote desktop ("Mesh Remote Desktop") alone.
- Reopening a Hyper-V VM console is faster. A console read taken within the last two minutes is reused instead of
  taking a fresh host read, which matches the window the server already trusts for the enhanced-session decision,
  so a console that is reopened after a recent read opens without the redundant read. A host that cannot be read
  in time still opens the basic session, unchanged.

### Fixed

- Downloaded .rdp files no longer open as "corrupted" in the Windows Remote Desktop client. The server had signed
  the .rdp with its TLS serving certificate, which the client rejects because it is not a code-signing certificate;
  the signature math was valid but the certificate's purpose was wrong. The .rdp is now signed only with a
  code-signing-capable certificate, and otherwise ships unsigned, so it opens with a one-time "unknown publisher"
  prompt rather than being refused.

## [1.0.0-rc.46] - 2026-12-19

Hyper-V management, wave 2 (ADR-0099): external virtual switches, an ISO library, and replication.

Ships with patching engine 1.13.38.

### Added

- Hyper-V external virtual switches. An operator can create an external virtual switch bound to a chosen physical
  adapter, change a switch, and remove one, from the console. Any change that could cut the host off its own
  network is armed with an automatic revert: unless the operator confirms the host is still reachable within a
  short window, the change rolls back on its own, and a banner shows the armed change and its deadline. The module
  refuses to bind a switch to the adapter the host is reached over.
- Hyper-V ISO library. Download an installation ISO to the host over BITS with a SHA-256 check, attach it to or
  eject it from a virtual machine's DVD drive, and delete it, from the console.
- Hyper-V replication (ADR-0099, ADR-0117). Enable and configure Hyper-V Replica to a replica host, run a planned
  failover (switch-over) in either direction with the guest shut down gracefully, test failover, reverse the
  direction, and remove replication. A two-phase fresh read confirms the primary is prepared and powered off
  before a switch-over; a typed break-glass acknowledgement lets an operator force past a replica that cannot be
  reached, but never past a switch that already happened or a mismatched peer.

## [1.0.0-rc.45] - 2026-12-17

Windows agent tamper protection (ADR-0116).

Ships with patching engine 1.13.37.

### Added

- Windows agent tamper protection, server side (ADR-0116). An organization administrator can switch it on and set the
  one uninstall password in the organization's Agent settings tab; setting and showing the password ask for a second
  factor and are audited. The server keeps the password sealed and gives Windows agents only an argon2id verifier in the
  heartbeat answer. Agents report attempts on their protection to a new endpoint, which raises the critical alert
  **Agent tampering** (also raised when the agent is uninstalled without a request); it resolves once the computer has
  checked in for 15 minutes with no new report.
- Windows agent tamper protection, agent and installer side (ADR-0116). When the organization has it on, the agent
  locks the EasyRMMAgent and MeshAgent services so that administrators can only read them (no stop, disable, delete),
  hides itself from Programs & Features (the MSI's `TAMPER=1` does the same at install time; the MeshAgent tray icon
  and `services.msc` are untouched), and checks both again with every few heartbeats: anything undone by hand is put
  back and reported with the account that did it when the Security log names one. `easyrmm-agent uninstall` and
  `msiexec /x ... UNINSTALLCODE=<code>` need the organization's uninstall code, checked offline; a refused attempt is
  reported. An uninstall the console instructs never asks for the code. See *Tamper protection* in the operations
  guide.

## [1.0.0-rc.44] - 2026-12-15

One console change.

Ships with patching engine 1.13.36.

### Changed

- The device page's MeshCentral remote desktop button is now named **Mesh Remote Desktop**, so it is no longer
  confused with **Remote Desktop**, Windows' own Remote Desktop beside it. The quick-connect menu, the dashboard and the
  session page use the same name.

## [1.0.0-rc.43] - 2026-12-14

Fixes from the rc.42 real-machine proofs. Two rc.42 entries did not hold on the real machines, the wallpaper on a brokered
Remote Desktop session and the copytruncate duplicates; their real causes are fixed here.

Ships with patching engine 1.13.35.

### Added

- A finished or canceled scheduled task can be deleted from the list (step-up, audited). Its runs and audit trail are kept.

### Fixed

- **A one-off scheduled task can be retried after its script was fixed.** The retry was refused because the script had changed
  since the task was saved, and a finished task could not be saved again, so the task's "failed" alert could never clear. The
  run report now offers "Retry with the current script": the operator confirms the script's new version, the task is pinned to
  it, and the change is audited. A retry without that confirmation is refused and no longer leaves an empty failed run.
- The session wallpaper is drawn on a Remote Desktop session that EasyRMM brokered. Windows answers the session's real
  connection only for a buffer of exactly the structure's size, and the agent passed a larger one, so it never learned the
  session's remote end.
- Log collection on Linux: after logrotate copies and truncates a log, the lines read before the rotation are no longer stored a
  second time. The agent hands the collector its log files as open descriptors, and every descriptor was named "audit", so the
  collector never recognised a file's rotated copy.
- Quick Assist on Windows: MeshAgent and the patching agent no longer open a console window on the user's desktop.
- The server no longer logs a database deadlock every 10 to 30 minutes between an agent's check-in and the MeshCentral device
  sync (since rc.42). The check-in locked its device row more strongly than it needed when it stored the device's roles and
  job keys, which waited on the sync while the sync waited on the check-in; each side then failed until its next round.

## [1.0.0-rc.42] - 2026-12-14

Fixes from the rc.41 real-machine proofs.

Ships with patching engine 1.13.34.

### Fixed

- **Repair brings back an agent whose update went wrong after the server was upgraded.** The repair from the recovery copy only trusted the builds of the server's current release, so a device left on the previous build by a failed self-update could not be repaired once the server moved on. The server now keeps every agent build it or the project published (rc.1 to rc.41 from the releases' checksums, and each release's own builds from its first start), and trusts a recovery copy that is one of them for the device's system and architecture.
- Restoring an SSH host or user key with the keystore open no longer hangs for a minute and fails, holding up every other audited action on the server meanwhile. The key is read and its reading audited in the same transaction as the job. The first SSH key regenerate in an organization had the same problem and is fixed too.
- Removing a device no longer leaves a "discovered" device made from its remote-control node: the device sync now waits for a removal in progress before it reads which nodes are known.
- An agent of an earlier release whose SSH key results use the long key type names (`ssh-ed25519`, `ecdsa-sha2-nistp256`, `ssh-rsa`) is accepted again. A winmod result a module refuses now ends the run as failed with the reason, and the agent is answered once, instead of sending it again every minute.
- **"A scheduled task failed" alerts stay open.** The alert sweep resolved them 30 seconds after they opened ("policy deleted"), because it only spared the alert kinds it knew had no policy. It now spares every alert kind that no policy owns (also the CA backup and Hyper-V alerts, which the sweep resolved the same way). A task's alert still closes when the task next finishes on that computer, or by hand.
- Log collection: after logrotate copies and truncates a quiet log, the lines read before the rotation are no longer stored a second time.
- Quick Assist on Windows: a standard user's session gets remote control again. The MeshAgent folder kept only System and Administrators, so the user's own MeshAgent could not start ("Access is denied"). The consent text and the error line in the window are no longer cut off.
- The session wallpaper is drawn on a Remote Desktop session that EasyRMM brokered. The agent recognised a brokered session by the address the client reported for itself; it now matches the session's real connection against the relay's own.
- Time across the fleet: after **Apply now** the Time tab shows the new settings once the change has run, instead of the old ones until the next sweep.
- The fleet encryption report no longer counts a decrypted volume as suspended.
- Hyper-V: an import that failed and ended can be closed from the console, and an ended operation no longer blocks a restart of the Hyper-V service. A host settings change checks first that NUMA spanning can change (no virtual machine running) and changes nothing if not; a later failure puts the earlier settings back.
- The Hyper-V test scripts never change or remove an EasyRMM service, key, folder or task that a real machine already has. Before, a run on a real Hyper-V host deleted that host's agent service.
- The upgrade guide says to open the keystore after an upgrade when it uses a passphrase.

## [1.0.0-rc.41] - 2026-12-13

Hyper-V management, wave 1: seven areas of the Hyper-V tab. Off by default, like the rest of the module (ADR-0099).

Ships with patching engine 1.13.33, and with everything in 1.0.0-rc.40, which was never published.

### Added

- **Create a virtual machine.** New VM opens a five-step wizard (name and generation, processors and memory, disk, network and ISO, Secure Boot, TPM and review). The disk is new or copied from a template. It runs as one recorded operation, so a cut leaves a machine marked Incomplete that Resume finishes or Roll back removes.
- **VM settings.** General, processor, memory, firmware and boot order, TPM, version upgrade, integration services and resource metering, each a single change with the old and new value kept in the audit.
- **Checkpoints.** A checkpoint tree with create, rename, go back, delete and delete with everything after it. Going back first makes a checkpoint, and nothing is deleted by it.
- **Virtual disks and drives.** The Disks section and a VM's Hard drives and DVD drives cards: create, copy, convert, compact, expand, shrink, merge, delete, attach, detach and change the ISO. Disk chains, a disk another machine uses and a boot disk are refused. A copy or convert reserves the space it needs and refuses if the disk grew since it was read.
- **Virtual switches and adapters.** The Switches section (private and internal switches, rename, notes, change between private and internal) and a VM's Network card (add, change and remove an adapter). A change to an external switch is refused.
- **Export, import and move storage.** Export a machine or a checkpoint, check a folder before importing it, import in place or with a new ID, and move a machine's storage to a new folder while it runs. A failed import or move is rolled back, and the old folder is kept for Leftovers.
- **Host settings, service restart and health.** Default VM and disk folders and NUMA spanning on the Overview, a restart of the Hyper-V service (refused while any Hyper-V job runs or the computer is clustered), and a health read that raises alerts for a stopped Hyper-V service, a critical VM, a lost heartbeat, an unhealthy replication and old checkpoints.

### Fixed

- Checkpoint create, delete and go back wait for Hyper-V's lists to show the change (they lag the job by seconds), find the new checkpoint on a VM that had none, and read which checkpoint the VM is at from its settings.
- Creating a VM from a copy of a disk that no VM uses no longer fails.
- Hyper-V on Windows Server 2025 refuses to turn a fixed MAC address back to automatic. The adapter change is now refused with that reason before anything else changes; remove the adapter and add it again.
- Deleting a virtual machine, or any action that adds or removes a disk, switch or checkpoint, now drops those lists too, so they never show a stale row.
- Refusals that happen before an operation starts (a disk of the wrong type, an ISO that is missing, a checkpoint renamed, and others) now settle the record as not started instead of waiting for the journal.

## [1.0.0-rc.40] - 2026-12-12

Fixes from the rc.39 proofs, four finished features, and a faster Windows CI run.

Not published: its release stopped because it kept engine 1.13.32, which rc.39 had published. Everything below ships in 1.0.0-rc.41.

Ships with patching engine 1.13.32.

### Added

- **Time across the fleet** (ADR-0086, amendment 1). A Time tab on every organization, site and group sets the time servers and the time zone for its Windows and Linux computers as a policy that the server re-applies, shows each computer against it, and adds the clock drift and not-synchronized alerts. A computer the server refuses for a wrong clock (401 `clock_skew`) is now recorded, and raises one **Clock is wrong** alert that says how far and which way instead of a plain "agent silent". Linux computers are read and set (chrony, systemd-timesyncd). A manual time source on a domain member or domain controller is refused unless confirmed; the PDC emulator is exempt.
- **BitLocker and LUKS actions, and a fleet encryption report** (ADR-0081, amendment). Suspend, resume, decrypt, back up a recovery key to Active Directory or Entra, and replace a recovery key from a computer's page, each with a typed name and a step-up. A new Encryption tab on every organization, site and group lists every volume and why one is not escrowed. A recovery key can be rotated on request for BitLocker and LUKS.
- **Scheduled maintenance, finished.** Every run now gets a report (done, partial or failed, with each computer), a notice when it fails and a **Scheduled task failed** alert on each failed computer. **Retry** reaches only the computers that failed. Sensitive steps (restart, shutdown, service stop, uninstall) wait for a second person to approve them, after a dry run that lists the computers by name; tasks that existed before the upgrade keep running. A Calendar tab shows the runs made, the runs to come and the maintenance windows.
- **Quick Assist shows a window, not a console.** The Windows program opens a branded window for the consent, the wait, the active session and the end, and no console. Branding (title, message and logo) is set in Settings, General. The program keeps a small support log, and MeshAgent is prepared while the request waits, so the session starts sooner after Allow.

### Fixed

- The session wallpaper follows the session a technician is viewing, RDP included. A Remote Desktop app session that EasyRMM brokered switches the wallpaper on by itself and is drawn on (and restored) alone; other users' sessions are never touched. An empty `Explorer\Wallpapers` key no longer fails the first draw with `EOF`.
- Linux SSH management: the agent, the server and the console now agree on every message (status, users, host keys, settings, sealed key backups). Before, the SSH tab, authorized keys, key generation and host key backups were refused or answered 500. A change's automatic revert deadline is now recorded.
- A quiet log file (under 256 bytes) that logrotate copies and truncates no longer loses lines, and dated rotated copies (`error.log-20261212`, `.0`, `.old`) are read too.
- Hyper-V: a console session no longer leaves a VM-connect grant behind; removing a computer from the console also removes the EasyPatch agent; Remote Desktop to an unlinked Linux VM is refused with `guest_not_windows`; force-removing a linked computer no longer gives a 500; a stale link held by an offline computer is released at the next install; an ended install drops the agent-less record it made.
- Hyper-V console: the viewer centres the display instead of leaving it at the left of a wide window. A new audited action, **Enhanced session mode** (on the host's Overview), turns on the host's enhanced sessions; the console then fills the window and falls back to a basic session by itself if the guest cannot do it (ADR-0104, amendment).
- Quick Assist on Windows: the folder that holds a session's files and the support log (under `ProgramData` for an elevated run) now has its own protected permissions, so other local users can no longer read them, including the EasyPatch agent's data and key, while a session runs.
- Listing the saved log searches with log collection not configured answers "unavailable" instead of failing with an internal error.
- The Windows CI self-test runs four at once, so the Windows agent job takes about 73 minutes instead of 130.

## [1.0.0-rc.39] - 2026-12-11

Fixes from the rc.38 proofs.

Ships with patching engine 1.13.32.

### Fixed

- Compliance content loads again on upgraded servers: controls changed since rc.15 now carry new versions, and a test refuses a changed control without a version bump.
- **Docker (and any installed service) now shows in Logging, Applications, even when it logs only at info.** The agent found Docker, but
  dockerd writes every line at journal priority 6, so the "warning and above" read shipped nothing and the application never appeared.
  The collector now reports each application it finds installed once, whatever the level or volume of its logs, and reads the `level=`
  that dockerd and containerd put in their lines, so a `level=error` line is shipped as an error. The level policy is unchanged.
- **No lines are lost at a logrotate `copytruncate`.** The lines written between the last read and the truncation exist only in the
  rotated copy. The collector now reads them from the newest uncompressed sibling copy that is at least as long as its offset and starts
  with the same bytes, then continues at the start of the live file, with no repeats. A tail over 16 MiB, or no matching copy, keeps the
  old behaviour and is logged once and counted.
- **The packet viewer's list loads.** Its first request asks for rows from offset 0, and sharkd refuses a `skip` of 0 ("must be a positive
  integer"), so the list stayed on "Loading…". The server now leaves a zero `skip` out (the default is 0), treats a `limit` of 0 as the
  most, and says "zero or more" for a negative or fractional one. The list shows the error when a request is refused.
- **Install now works for a saved Office deployment.** The job layer looked for the saved package only in the software catalog, so every deployment job (and auto-install on check-in) was refused with "That saved Office package does not exist." It now also accepts the deployment itself, in the same organization.
- **Undo restores the Default profile and offline users in Windows tweaks.** The runner could not find what an apply had saved for hives it loads itself, so undo fell back to upstream's value. It now compares the scope and the key after the hive name.
- **A Windows feature that needs a restart no longer runs its later steps (NFS).** The item now says "Windows must restart to finish enabling ...; restart and apply again" instead of failing on a missing `nfsadmin`.
- **Device package search says so when nothing matches**, and a test now holds the real winget answer.
- **The Windows Update health mark appears within a check-in.** The agent sends the four Windows Update services at every check-in, not only with the daily inventory, so a disabled `wuauserv` is flagged within minutes and cleared when fixed.
- **Repair Windows Update with store reset no longer fails on "Access denied".** It stops the running dependents of the Windows Update services first, renames only when everything stopped, and always starts them again.

## [1.0.0-rc.38] - 2026-12-11

**1.0.0-rc.37 was tagged but never published:** its release run stopped at the coverage gate, because `agent/client` came in at 89.9%
against its floor of 90%. This release contains everything listed for 1.0.0-rc.37 (and, through it, 1.0.0-rc.36); their notes are in the
next sections of this file. The only change is the fix below.

Ships with patching engine 1.13.31 (the version follows the release; no change to the engine).

### Fixed

- **`agent/client` no longer sits on the coverage floor.** Its own tests covered 89.7%, and one more statement (a dial to a server
  that is gone) was reached only by a reconnect that raced the end of a test in `agent/channel`, in about half the runs. The package's
  own tests now cover more than 93% on every run, so the gate does not depend on another package's timing. The floor is unchanged.

## [1.0.0-rc.37] - 2026-12-10

**1.0.0-rc.36 was tagged but never published:** its patching engine image failed the security scan, because the .NET 10.0.15 runtime in
it has four high-severity findings, all fixed in 10.0.16. This release contains everything listed for 1.0.0-rc.36 (its notes are in
the next section of this file), plus Linux SSH management, AD CS backup and restore, and .NET 10.0.16.

Ships with patching engine 1.13.30 (built on .NET 10.0.16; the engine's own code is unchanged from 1.13.29). Three database migrations
(00217 to 00219) on top of rc.36's.

### Added

- **Manage SSH on Linux computers (ADR-0102).** A new **SSH** tab on a Linux computer shows sshd's settings and the file each comes from,
  changes them behind keep-or-revert (the change is previewed, applied with the computer's name typed and put back by itself unless you
  keep it; the time to test is 5 to 30 minutes), lists and edits each account's authorized keys, and backs up and puts back host keys and
  account key pairs. Private keys leave the computer only sealed to your organization's key. The checks that stop you locking yourself out
  use the computer's real sshd ports.
- **An SSH key library for each organization (ADR-0102).** Make or import keys, show or download a private key with a reason and the
  key's name typed, and add a key to a Linux computer. Adding a key needs your second factor, and the dialog follows the job to its end.
- **Back up and restore a certificate authority (ADR-0103).** Scheduled or manual backups of a Windows CA, with or without its private
  key; verify, download and show the password (a second person approves where the organization asks for it); restore in place, which
  puts revocations and certificates issued since the backup back and never lets the revocation list number go backwards. Restoring onto
  a rebuilt server is not built.

### Fixed

- Go 1.27.5 and golang.org/x/net 0.64.0 for GO-2026-7037/7038/7039/7049/7051/7052.
- The Hyper-V VM install check no longer reports a certificate failure when the server answers with an HTTP error.
- **The patching engine image passes the security scan.** The engine runs on .NET 10.0.16 (SDK 10.0.405), which fixes the four
  high-severity findings in 10.0.15. The Windows agent installer bundles the 10.0.16 runtime.
- The CA backup download link would have stopped the server from starting because its route clashed with another; it is now
  `/api/v1/ca-backup-downloads/{token}`.
- A computer's CA backup policy follows it to another site and ends with a move to another organization.
- The alert detail names the CA backup alerts.

## [1.0.0-rc.36] - 2026-12-10

Ships with patching engine 1.13.29 (Windows Update health, repair and install retries). Seven database migrations (00210 to 00216) and
one in the log store. A new image, `easyrmm-pcapview` (the packet viewer), is built, scanned, pushed and pinned by digest with the
server image. This release is the owner's 2026-12-10 batch, in the order the items were asked.

### Added

- **Remote desktop in your own Remote Desktop app (ADR-0107).** A secondary **Open in Remote Desktop app** menu item downloads a
  signed `.rdp` file that connects through an RD Gateway on the server's own port 443. The gateway is open only while a single-use
  token is outstanding. It works for a Hyper-V VM's console, a VM's guest Remote Desktop and an installed Windows device. Three
  organization switches control it.
- **One-click Hyper-V access and saved accounts (ADR-0108).** Accounts can be saved for a group, a site or an organization as well as
  for one device, with a Credentials tab to edit them. The window for a VM console or Remote Desktop opens at once and picks the
  account itself: your own saved one, then a shared one, then a temporary one the host makes, and only then one question. The
  Remote Desktop buttons are split buttons and open a new window by default. The `.rdp` download from the browser is fixed (it was
  sent as base64 text).
- **Installing the agent in a Hyper-V VM is one action.** The dialog checks every server address from inside the VM, installs, and
  asks one question only when something is missing. A failed check is now recorded and audited, and it names the address that failed.
- **Windows Update health and repair (engine 1.13.29).** The Windows agent reports the services Windows Update needs. The engine
  marks a computer whose update service is broken and offers **Repair Windows Update**. Failed installs are tried again a set number
  of times (`maxInstallRetries`, default 2). An optional policy restarts a computer after an automatic install that needs one
  (`restartAfterInstall`, off by default).
- **WinUtil items on Windows computers (ADR-0109).** A **WinUtil** tab, on Windows devices only, lists the tweaks, toggles, features,
  fixes, debloat items, DNS providers and applications from one pinned release of the WinUtil project. EasyRMM's own runner applies,
  undoes and checks each one; nothing is downloaded from the internet at run time, and a weekly pull request moves the pin.
  New permission `winutil.run`.
- **Packet capture (ADR-0110).** A device's **Packet capture** tab captures with `tcpdump` (Linux; installed with apt or dnf when
  missing) or `pktmon` (Windows), within a time and size limit, uploads the file in resumable chunks and opens it in a
  Wireshark-style viewer (packet list, protocol tree, bytes, display filters, Follow stream). The viewer is `sharkd` in a new
  `pcapview` container with no network. Permissions `capture.run` and `capture.view` (Site Administrator and up); starting, opening,
  downloading and deleting need a step-up and are audited. A capture is deleted after 7 days (`EASYRMM_CAPTURE_RETENTION`).
- **Session wallpaper (ADR-0111).** While a technician has a remote desktop session open, the agent shows the device's details on the
  desktop and puts the user's own wallpaper back afterwards, also after a crash. An organization setting turns it off (on by default).
- **Package index and package managers (ADR-0112).** The package picker searches the server's own daily copy of the winget, Chocolatey,
  apt and dnf package lists, so it answers at once. winget and Chocolatey are kept on every Windows computer and shown on a card, with
  a Repair button.
- **Office deployments and install on check-in (ADR-0113).** A saved Office choice for an organization, a site or a group, with
  **Install now** and a switch that installs it on new computers at check-in. A **From EasyRMM** source keeps a copy of the Office
  files on the server (up to 40 GB) so computers do not each download them. Software policies can also install on check-in.
  Licence modes are sign-in and KMS; there is no MAK.
- **Logging platform (ADR-0114).** The **Logging** module has a live view of events as they arrive (the agent follows a computer
  every 2 seconds while someone watches), charts on an Overview, Applications and Computers views, and many more sources:
  nginx, Apache, BIND, DHCP, Docker, PostgreSQL and others on Linux; DNS Server, Active Directory, DFS Replication, DHCP Server,
  HTTP.sys and, when asked, IIS and DHCP audit logs on Windows. Blocks are compacted every hour and carry a bloom filter, so text
  searches skip blocks that cannot match.

### Changed

- **Settings pages share one layout.** Twelve Settings pages use the same grid components (spec in `docs/development/settings-layout.md`).
- **Remote display fills its window and follows its size.** The remote desktop view takes all the space it is given and sends its new
  size to the computer when the window is resized.
- **The release builds, scans, pushes and pins the packet viewer image** with the server image, and every end-to-end compose run starts it.

### Fixed

- The smartctl hardware test no longer fails now and then with a "bad file descriptor" while cleaning up: it waits for its fake
  program to finish first.

### Internal

- A test checks that the newest `jobs_kind_check` migration lists every job kind the server can create, so one branch's migration can
  no longer drop another's kind.

## [1.0.0-rc.35] - 2026-12-08

Ships with patching engine 1.13.28 (no engine change; the version moves with the release). No database migration.
The `easyrmm-v1.0.0-rc.34` tag has no release: its release run failed twice on one test that raced the agent's stream
registration. Everything listed under rc.34 below (the one-click console and the five Office fixes) first ships here. The fix to that
test is test-only; no product code changed for it.

### Added

- **Saved sign-ins for a Hyper-V VM's Remote Desktop.** The guest Remote Desktop dialog offers the same saved accounts as a device's
  Remote Desktop, with a **Save this account for next time** tick. The VM console's typed-account form has the same tick. Saved
  passwords never come back to the browser. A VM that is not linked to a computer has nothing to save against, so it asks for the
  account each time.
- **A Microsoft Office tab on the Software page.** **Install Office** moves there from the catalog toolbar.

### Fixed

- **Installing the agent in a Linux VM no longer fails at once with `bad_params`.** The server and the agent now agree on the
  parameters, and a test runs the server's real parameters through the agent's strict reader so they cannot drift apart again.
- **The server refuses VM Remote Desktop to the host's own addresses.** Before, only the agent refused. With no fresh facts about the
  VM the server now refuses (`console_info_needed`), and the dialog reads them again and retries once.
- **A second Install click during an install says `already_running`**, not `vm_busy`.
- **The VM install check tests every name the agents will use**, from inside the guest: the EasyPatch and MeshCentral addresses as well
  as the server's. It refuses before a token is made, and names the host that failed.
- **The `EasyRMM-InstallClean` task is removed** after an install and after a cancel.
- **Removing a device removes both agents.** The EasyPatch agent is now removed with the EasyRMM agent and MeshAgent.
- **A VM with only part of the agent is `partially_installed`**, and Install repairs it. `already_installed` now means a running,
  enrolled agent.
- **A test that raced the agent stream registration** (`TestEveryEndOfATemporaryAccountSessionTellsTheAgent`) now waits for it. Test-only change.

## [1.0.0-rc.34] - 2026-12-08

Ships with patching engine 1.13.27 (no engine change; the version moves with the release). Database migration 00209.

### Added

- **A Hyper-V VM's console opens with one click, with no account typed.** The host's agent makes a temporary local account for that one
  session, gives it console access to that one VM and nothing else, and removes it when the session ends, however it ends. If the
  agent stops, the account is removed when the agent starts again, and it stops working at its expiry. The account form stays behind
  **Use another account**, and shows by itself, with one sentence, when the host cannot make an account (a domain controller, a
  policy that denies network sign-in to local accounts, Hyper-V tools without the access commands, an older agent).
  The audit log names the account, never its password. [Guide](docs/operations/hyperv-access.md#the-console).

### Fixed

- **The console says why a host refused.** It said "could not be reached" for every refusal.
- **The "Account created" detection ignores the console's own accounts.**
- **Office: Change channel works.** It asked the new channel for the build already installed, and Microsoft's server answered 400.
  A failed Office job now says the first real error and a plain cause.
- **Office: a cancelled install no longer leaves Office "partly installed".** Install waits for the background work; Uninstall
  finishes the interrupted install, removes it, and says how much it cleared.
- **Office LTSC with KMS now gets its key.** The product's volume key is installed, the KMS host and port are written, and a failed
  activation says why in one sentence.
- **Office: adding Visio or Project to installed Microsoft 365 Apps installs it.** It ended "successfully" with nothing added.
- **Office: installing another language adds it** instead of answering "already installed".

## [1.0.0-rc.33] - 2026-12-08

Ships with patching engine 1.13.26 (no engine change; the version moves with the release).

### Added

- **Install the EasyRMM agent in a Hyper-V VM with one click (Windows and Linux machines).** Right-click a VM and choose **Install EasyRMM
  agent**. EasyRMM checks the machine through PowerShell Direct, you type an account of the machine and confirm, and the host
  starts the installer inside it (a Linux machine through SSH from the host, with a password or a key, a sudo password if the account needs one, and the machine's host key checked against the fingerprint you confirmed). The token works once, for one hour, is never kept and is revoked when the install ends. The
  new device is linked to the VM. The VM needs a network path to the EasyRMM server. The line is shown but off, with the
  reason, when the VM is not running or is already linked to a device. While an install is open the VM cannot be stopped,
  restarted, saved, reset or deleted (`agent_install_running`). New messages: `sudo_password_wrong`, `ssh_key_invalid`, `ssh_unreachable`.
  [Guide](docs/operations/hyperv-access.md#installing-the-easyrmm-agent-in-a-virtual-machine).

### Fixed

- **A VM's console and remote desktop through the host no longer end after 30 seconds.** The host agent gave up waiting for the
  server's first check a moment before it came. The server now checks every 10 seconds, and the agent waits 45.
- **A screen nobody touches stays up.** The remote desktop service dropped a session that sent it nothing for 15 seconds; the server
  now sends it a small "still here" message every 5 seconds.
- **A refused host account says so.** A session that fails because the host's account is wrong now ends with "host account refused",
  not "agent stream closed".
- **Opening a second session says which one it replaced**, also when it is your own other window.
- **A guest whose network adapter is off answers "address unknown" within about 12 seconds**, not after the 30-second timeout.
- **The server refuses guest remote desktop to an address that is not the VM's**, such as the host's own addresses, when the
  host's last report is under 10 minutes old.
- **The VM's IPv4 address on the default network comes first** in the list the dialog offers; internal, NAT and IPv6 addresses come last.
- **Signing out or revoking a web session ends that person's sessions within 5 seconds**, not 30.
- **A data race in the relay is fixed.** The handshake with the remote desktop service read the saved password while a closing session
  zeroed it; the handshake now has its own copy, zeroed when it is done.
- **A test of the Hyper-V relay no longer fails now and then.** It counted a close job that an earlier session sends on its
  own clock as a job started by a refused password.

## [1.0.0-rc.32] - 2026-12-07

Ships with patching engine 1.13.25 (no engine change; the version moves with the release).

### Fixed

- **The Hyper-V console and remote desktop through the host open again.** Every open failed with "params.streamUrl is not in
  the form expected": the server sent the agent a relative stream path that its own check for the job refused. The check now
  accepts exactly that path. A new test builds the job's parameters, runs them through the real check and hands the same
  bytes to the agent's own reader, so the two sides cannot drift apart again.
- **A real virtual machine no longer answers "not found" after a console was opened or closed.** Opening or closing a
  console wiped the host's saved list of virtual machines, so the next open found nothing. The console jobs now keep it.
- **A virtual machine started in Hyper-V itself is explained, not just refused.** When the last list says the machine is
  Off or Saved, the message now says how old that list is and tells you to refresh it if you started the machine since.
- **The `.rdp` file names an address your computer can reach.** It used the first address the host reported, which was the
  host's address on an internal Hyper-V switch. The host now reports which adapter each address is on and which holds its
  default route; the dialog offers the addresses, the host's main one first, and puts internal and NAT switch addresses
  last. The file also sets `negotiate security layer:i:0`, as the console's Remote Desktop recipe needs. Not yet proven
  with a real `mstsc`.

## [1.0.0-rc.31] - 2026-12-07

Ships with patching engine 1.13.24 (no engine change; the version moves with the release).

### Added

- **One-click Microsoft Office install** ([guide](docs/operations/software.md#installing-microsoft-office),
  [ADR-0105](docs/architecture/adr/0105-one-click-microsoft-office-install.md)). **Install Office** on a Windows device's
  Software tab, on Jobs and on the Software page opens a wizard: Microsoft 365 Apps or Office LTSC 2024 or 2021, the suite,
  Visio and Project, the update channel and a version, languages, 64-bit or 32-bit, apps to leave out, Office LTSC
  activation with KMS (a host, or found through DNS), what to do with older Office, and a review that shows which
  computers would be refused and why. Each computer downloads Office straight from Microsoft. It is checked first: the
  Windows version, free disk space, a restart waiting, open Office apps and another install running stop the job before
  anything changes.
- **Office after it is installed.** A device's Software tab shows its Office, with **Update**, **Repair** (quick repair),
  **Change channel** and **Uninstall**. The row is read from the computer's installed-program list, so it shows no update
  channel.
- **Office in the catalog and in policies.** A named Office choice can be saved and installed by policy. Policies and
  scheduled tasks cannot close open Office apps or remove older Office.
- **An Office Deployment Tool upload.** If your computers cannot reach Microsoft's download page, upload the tool once
  (one per organization). Each computer still checks that Microsoft signed it before it runs it.
- **Package ID search.** Every Package ID field suggests packages as you type. Chocolatey is searched by the server in the
  public community catalog. apt, dnf and winget are searched on a computer, with its own package manager, and the picker
  says which computer. Anything you type is still accepted.
- **One switch for outbound lookups.** Settings, General, **Outbound lookups** turns off the server's lookups of
  community.chocolatey.org and of Microsoft's Office release list. It is on by default.

### Fixed

- **The Linux firewall wizard no longer misses an SSH port (safety).** The wizard took the SSH ports from the list the
  computer last reported, however old, so a policy could be built without a port sshd had since started to use. The computer
  now also reads `Port` and `ListenAddress` from `sshd_config` and `sshd_config.d`, next to its listening sockets. The
  server sends the ports it built the policy on, and a preview or apply is refused (`ssh_ports_changed`) when sshd
  listens on others. On Windows, the Remote Desktop and OpenSSH ports also come from the listening ports of their services.
- **A firewall change settles when the agent comes back.** A computer that was away at a change's deadline now has the
  change read at its first check-in after the gap (at most once in five minutes), so an `armed` record no longer sticks.
- **Editing the description of a built-in Windows firewall rule is refused before anything changes.** Windows supplies that
  text and does not keep a new one.

Not yet proven on a real Office install or a real computer: the Office and search work, and the three firewall fixes, come
with the test-machine proofs after this release.

## [1.0.0-rc.30] - 2026-12-07

Ships with patching engine 1.13.23 (no engine change; the version moves with the release). The `easyrmm-v1.0.0-rc.28` and
`easyrmm-v1.0.0-rc.29` tags have no release: their release runs stopped at their first checks, because this changelog had no
rc.28 section and the engine's changelog had no 1.13.23 section. Everything below first ships here.

### Fixed

- **A VM's console and remote desktop through the host work.** On 1.0.0-rc.27 every **Console**, **Remote desktop through the
  host** and `.rdp` download answered with a server error, because a table they read was not in that release. It is now. A
  new test reads every table the server's SQL names and fails if one is missing after all migrations run, and no test makes
  its own copy of a table a migration should make.
- **An Off or Saved VM says so.** Opening its console answers "the VM is not running" instead of an error, and a failed
  lookup of the VM's guest link answers with its own message.
- **Remote desktop through the host refuses cloud metadata addresses** (`169.254.169.254`, `fd00:ec2::254`) at the server,
  before anything reaches the host. The host's agent still checks that the address belongs to the VM.
- **A test of the Hyper-V stand-ins no longer fails** when the build machine has the real Hyper-V types loaded; each case runs
  in a fresh PowerShell, and a type that is still loaded is reported as a skip that names it.

### Added

- **Which EasyRMM device a VM is.** EasyRMM proposes a match when a VM and a device of the same organization share a serial
  number or a network adapter's address; it never links them by itself. **EasyRMM device…** on a VM's menu links, refuses or
  unlinks (with `hyperv.manage`; linking asks for your second factor). A linked VM shows its device, the device's Overview
  shows its VM and host, and an organization's and a site's **Virtual machines** tab lists their VMs.

## [1.0.0-rc.27] - 2026-12-07

Ships with patching engine 1.13.22 (no engine change; the version moves with the release).

### Added

- **A VM's console in the browser** ([guide](docs/operations/hyperv-access.md),
  [ADR-0104](docs/architecture/adr/0104-reaching-a-hyper-v-virtual-machine.md)). On a Hyper-V host's VM list, **Console**
  opens the VM's screen like Hyper-V Manager's, through the host's agent. The EasyRMM server never needs a route to the VM. A
  second person who opens the same console takes it over, and is warned first.
- **Remote desktop through the host.** **Remote desktop through the host** opens an RDP session to a VM's address, checked by
  the host, in the browser. You can also download an `.rdp` file for it.
- **A sessions list.** The host's Tasks section lists the open console and remote desktop sessions: who, which VM, since when
  and until when. The person who opened one, or anyone with `hyperv.manage`, can end it. A session ends when its computer
  moves to another organization.
- **A new permission, `hyperv.console`**, to open a console or download its `.rdp` file. It is **off for Technician**; Site
  Admin and above have it. Remote desktop through the host needs the existing remote desktop right.
- **A `guacd` container.** The console speaks RDP through Apache's guacd 1.6.0, which runs alone in a Docker network of its own
  with no route out, no published port, a read-only root and no capabilities. Upgrading adds it by itself: `setup.sh --upgrade`
  picks the network and the release's manifest pins the image by digest. Nothing is done by hand
  ([Upgrading](docs/operations/upgrading.md)). The image is scanned for known vulnerabilities on every change and every week.

### Fixed

- **The agent's recovery copy.** When another program, an antivirus scan for one, holds the old recovery copy and the rename
  fails with "Access is denied" or a sharing violation, the agent now tries again for about two minutes (five tries) instead
  of waiting for its next start.
- **The firewall wizard shows its preview.** The preview of a change was kept but never reached the screen; it does now.
- **A firewall change the host never answered for no longer blocks the computer.** A change still waiting more than 20 minutes
  after its deadline becomes "unknown" and stops blocking other changes, and one last status read is sent. If the host answers
  later, its answer replaces "unknown". Changes already stuck on an installed server heal on their own after the upgrade. A
  status read that failed is tried again after five minutes.
- **A description edit on a Windows firewall rule is kept.** The rules list now returns the description and the edit form starts
  from it, so an edit, or clearing it, is sent and checked.

## [1.0.0-rc.26] - 2026-12-06

Ships with patching engine 1.13.21 (no engine change; the version moves with the release).

The rc.25 tag's release run failed on a browser test (`gpo1.spec.ts`: a background agent loop outlived its test and failed the
next one), so rc.25 was never published. Its changes (Hyper-V failure safety, the tree Group Policy editor, the folder picker for
"Share a folder") first ship in rc.26, which also fixes that test.

### Added

- **The firewall policy wizard, on Windows and Linux** ([guide](docs/operations/firewall.md),
  [ADR-0101](docs/architecture/adr/0101-firewall-library-editing-and-inbound-policy.md)). **Policy wizard** on a computer's
  Firewall tab sets one inbound policy for the whole computer: new inbound connections are blocked, and only what you choose is
  allowed.
  - **Services from the library**, on the computer's own SSH and Remote Desktop ports (never a guessed 22 or 3389), with who may
    connect: anyone, the local network, the management networks, or typed addresses. Extra ports, ping, and (on Windows) the
    network profiles.
  - **The management networks are always allowed in full.** Allow rules that are already there are **kept**; each can be turned
    off with its own tick and is never deleted. Rules the wizard cannot read need your tick. Group Policy and Windows' own rules,
    Core Networking, EasyRMM's and its agents' rules, the rules of a role the computer runs, and a rule an open session uses are
    never offered to turn off.
  - **Safe to try.** A preview changes nothing. Applying needs a fresh preview, a second factor and the computer's name typed. The
    computer arms the way back first, allows before it blocks, checks itself, and puts everything back at once if anything is
    wrong. Then you test your sign-in and keep the change, or it goes back by itself, within a minute after the countdown ends.
  - **Take the policy away** later from the same wizard, behind the same keep or revert. It removes only what is still as the
    policy left it.
  - Linux: nftables, iptables, firewalld and ufw. Windows: the Windows Firewall.
- **Rules EasyRMM did not add can be changed on Windows** (edit, turn on or off, delete), including outbound rules, behind a
  3-minute revert that EasyRMM keeps by itself once the computer can still reach it. A rule that cannot be put back exactly
  (IPsec, Store app, owner) is refused.
- **Groundwork for Linux modules**: a module can run on a Linux computer through the same catalogue as the Windows ones, a run
  can hand files back, and a run can be given large inputs. Nothing in the console uses it yet.

### Changed

- **One way to keep or put back a Windows change.** The wizard's policy and the rule changes use the same keep, revert and
  status jobs. The computer drops its records of finished changes the next time a change is made.
- The countdown banner says the computer puts the change back within a minute after the deadline (it took 20 to 25 seconds in
  tests), and names a change that takes a policy away.
- The library's SSH and Remote Desktop entries take the ports the page's own read of the computer gives, and the wizard's route
  when it gives none.
- Windows' keep-or-revert and the Hyper-V host runner share one library of host helpers (no change in what Hyper-V does).
- Migrations 00201 (the job kinds and module name the wizard, the Windows change jobs and the Linux module framework use) and
  00202 (files of a script run).

### Fixed

- A browser test (the Group Policy and Defender specs) no longer lets its background agent loop run into the next test.

## [1.0.0-rc.25] - 2026-12-06

Ships with patching engine 1.13.20 (no engine change; the version moves with the release).

The rc.23 tag's release run failed on a date test in the audit forwarder, so rc.23's changes first shipped in rc.24. rc.25
is the first release built from a clean main since.

### Added

- **The Group Policy editor is laid out like the Group Policy Management Editor** ([guide](docs/operations/group-policy.md)).
  The Settings tab has a tree on the left (Computer Configuration and User Configuration, each with Policies and Preferences,
  and the ADMX categories under Administrative Templates) and the settings of the chosen place on the right. A number beside a
  node is how many settings the GPO has there. **Edit** on a GPO row, in its details, and after you create a GPO opens it.
  **Pop out** opens the editor in a window of its own. Double-click or Enter opens a setting; **New** is the same button
  wherever Windows allows adding. Edits that wait for review (audit policy, scripts) show in a "Pending changes" bar with
  Review and save or Discard. Every card of the Group Policy module can be collapsed, and remembers it. A place with no editor
  here still shows, with the reason.
- **Event Log settings in a GPO** (Security Settings, Event Log): maximum size, retention method, days, and restrict guest
  access, for the System, Security and Application logs.
- **A folder picker for "Share a folder"**: **Browse** opens a tree like Windows' "Browse For Folder", with the disks and
  folders read from the computer when opened. It will not offer a drive root, the Windows folder, SYSVOL or the program
  folders. The same picker serves Hyper-V's ISO and disk-file choices.
- **Hyper-V failure safety** (phase 0c, [ADR-0099](docs/architecture/adr/0099-hyper-v-management.md),
  [guide](docs/operations/hyper-v.md)). An operation on a Hyper-V host is recorded before it starts, kept in a journal on the
  host, and followed by the server. Operations can be resumed, rolled back, closed or cancelled, and a record whose host is
  away can be closed from the console. While one is open, restarts and shutdowns of the host (a script, a maintenance window,
  a patching restart) are held, and a held one-off run waits for **Run now**. A hold ends on its own after the stall limit
  (a setting per organization, 1 to 48 hours) and raises an alert. A computer with an open operation cannot be moved to
  another organization or retired. New routes: the list and one operation of a computer, `close-offline` and `run-now`.
  Deleting a VM's files checks the list of registered VMs first and refuses what a registered VM uses.

### Changed

- **Group Policy errors say what failed.** A missing folder or file is `path_missing`, no longer "the domain has no such GPO";
  a missing PolicyDefinitions folder says which folder; every failure ends with the real cause. The same narrowing applies to
  the Active Directory scripts.
- Migration 00200.

### Fixed

- The first Security Settings file of a GPO that had none was dropped by the import; it is now listed in the backup and kept.
- A test that took a port for a certificate order could find it in use; it holds the port from the start.

### Removed

- The Group Policy editor's nine tabs and its "This list is read-only" badge, replaced by the tree.
- The separate Hyper-V file browser, replaced by the shared one.

## [1.0.0-rc.24] - 2026-12-06

Ships with patching engine 1.13.19 (no engine change; the version moves with the release).

### Added

- **Firewall rules, on Windows and Linux** ([guide](docs/operations/firewall.md),
  [ADR-0101](docs/architecture/adr/0101-firewall-library-editing-and-inbound-policy.md)).
  - **Drop-downs on every field.** On Windows: the program (installed programs, then their executables, or browse the
    computer), the service, the network adapter, the interface type, the ICMP type, the profiles, ports and addresses with
    Windows' own keywords, and edge traversal. On Linux: IPv4 or IPv6, ICMP, the network interface, the firewalld zone, the
    firewalld service or ufw profile, and ufw's `limit`. The lists come from the computer.
  - **Edit a rule in place**, whoever added it. On Windows a rule is picked by its own Name, so two rules that share a display
    name can be changed separately, and a Group Policy copy that shares the Name is never touched. Group Policy, Windows'
    own and Core Networking rules are shown read-only, with the reason. A new **Enable** and **Disable** on Windows. On Linux
    a replace works on nftables, iptables, ufw and firewalld, and needs a second factor and the computer's name.
  - **Add from the library**: 27 well-known services (HTTP, HTTPS, SSH, Remote Desktop, DNS, a domain controller, and so on)
    fill the form. SSH and Remote Desktop use the ports the computer reports and stay off until it has; EasyRMM never
    guesses 22 or 3389.
  - One right-click menu on both tabs, with the reason when an action is not offered.
- **Keep or revert for firewall changes** (also [ADR-0101](docs/architecture/adr/0101-firewall-library-editing-and-inbound-policy.md)).
  A change to a rule EasyRMM did not add is armed on the computer first and goes back by itself after 3 minutes unless it is
  kept; EasyRMM keeps it once the computer answers. Removing a template's extra rules uses the same mechanism on Linux, and
  its keep is the banner at the top of the tab. Only one change can wait on a computer; hardening apply and undo, and other
  writes, are refused with "revert pending" until it is kept or put back. The Linux side runs from a systemd timer, so it
  survives the agent stopping and a restart.
- **Device changes**: `GET /devices/{id}/changes`, and keep and revert for a change.
- **The keystore seals while it is sealed.** A sealed keystore no longer stops new secrets from being stored, when the
  organization already has its key; opening a secret still needs the keystore open. The credentials page says which applies
  ([guide](docs/operations/keystore.md)). New credential kinds for the keys and backups that later releases make
  (`ssh_key`, `ssh_host_key`, `ca_backup`), up to 8 KiB, with their own reveal permission
  ([ADR-0102](docs/architecture/adr/0102-managing-ssh-on-linux.md),
  [ADR-0103](docs/architecture/adr/0103-backing-up-and-restoring-a-certificate-authority.md)).
- Per-package coverage floors for `changes`, `changesapi`, `fwcatalog`, `linuxrevert` and the firewall packages.

### Changed

- **Removing a rule on Linux needs a second factor and the computer's name**, as changing one does.
- The Windows firewall scripts are built from parts (`gen.sh`), which CI checks against the committed scripts.
- Migrations 00197 to 00199.

### Removed

- The Linux firewall's own keep card and its `POST /devices/{id}/firewall/linux/template/keep` route: the banner at the top
  of the tab keeps a removal, as it keeps every change.

## [1.0.0-rc.23] - 2026-12-06

Ships with patching engine 1.13.18 (no engine change; the version moves with the release). A hotfix for rc.22.

### Fixed

- **The Windows log collector could not start** (rc.22). The service **EasyRMM Log Collector** failed with event 7000,
  "Access is denied", every minute: its account, `NT SERVICE\easyrmm-collect`, could not run the agent program in
  `C:\Program Files\EasyRMM\Agent`, which only SYSTEM and administrators could open. The agent now gives that account
  read and execute on the folder (inherited, so an updated program keeps it; no write, no delete) before it installs the
  service, and takes it back when the service is removed ([guide](docs/operations/log-collection.md)). A CI test now
  uses the same access list as a real install.
- **A keystore test could report a data race.** The test clock was replaced while the background reseal after a key
  rotation was reading it; the clock is now safe for concurrent use. Tests only; no change for operators.

### Changed

- **Newer third-party images**, each pinned by digest: PostgreSQL 18.7 (same major, no dump or restore), MeshCentral
  1.3.2 and Authentik 2026.8.7. An upgrade pulls them from the release's compose file. Fixable HIGH and CRITICAL
  findings in the Trivy scan:

  | Image | Before | After |
  |---|---|---|
  | postgres | 59 | 40 |
  | meshcentral | 150 | 38 |
  | authentik | 164 | 9 |

  What remains is in the images' own base packages and bundled libraries, and is fixed upstream only with a new image.
- Dependabot now watches `/deploy`, where the compose file pins these images. It skips PostgreSQL major versions
  (they need a dump and restore) and Authentik minor and major versions (a deliberate upgrade).

## [1.0.0-rc.22] - 2026-12-06

Ships with patching engine 1.13.17 (no engine change; the version moves with the release).

### Added

- **Windows computers now collect logs** ([ADR-0060](docs/architecture/adr/0060-collecting-logs.md), slice 3). When
  `logs.collect` is on, the agent installs and starts the Windows service **EasyRMM Log Collector** (`easyrmm-collect`)
  within a minute or two, with no agent restart, and removes it (with its spool and the access it was given) when the
  switch goes off or the agent is uninstalled, the MSI too. Before, the setting did nothing on Windows.
  - The service runs as the virtual account `NT SERVICE\easyrmm-collect`, not SYSTEM. A log is read only where its
    access list names the account, so the agent adds it with read access to each collected channel (Group Policy still
    wins). Where Configure logging is off, the agent does this itself and puts it back when collection stops.
  - Its spool, `C:\ProgramData\EasyRMM\Collect`, is open only to administrators and the service. The agent's own state
    folder is not readable by it.
  - It remembers the last record it read in each log: a restart, a reboot or an update neither loses nor repeats events,
    and a cleared log is read again from its start.
  - The agent checks the service every minute, starts it if stopped, fixes its configuration every hour and restarts it
    once when the agent starts, so that both run the same build. A service that is not running while collection is on
    shows as a failing reader, `service:easyrmm-collect`, on the device's Logs tab.
  - Limit: there is no Windows Filtering Platform filter around the service's network access; its code opens no
    network connection ([guide](docs/operations/log-collection.md)).
- **Restart agent.** A device action, and an item in the tree's row menu, restarts the EasyRMM agent on Windows and
  Linux. It needs `device.edit` at the site and the computer's name typed, is written to the audit log
  (`device.agent_restart`), and is refused while the agent is updating. The service manager does the restart, not the
  agent; the start watchdog is the backstop. An agent that is too old is told to update first.
- The Logs tab says "Nothing is collected from this computer", with the reason, when collection is on but no collector
  can run (an unsupported system, or the collector could not be installed). It is not shown while a collector runs.
- Per-package coverage floor for `agent/logcollect` (78).

### Fixed

- **The Hyper-V helper self-test failed on some runners** ("the cases did not catch: a changed reserve"). The space
  reserve is the larger of 10 percent and 20 GiB, so a changed divisor was invisible on disks under 200 GiB. The volume
  is now a seam, `Get-VolumeSpace`, which the case replaces with a fixed 1 TiB and 100 GiB volume.

## [1.0.0-rc.21] - 2026-12-05

Ships with patching engine 1.13.16 (no engine change; the version moves with the release).

### Added

- **ADMX category tree with keyboard navigation.** The ADMX browser in Group Policy uses a new tree like a device's
  section column: collapsing branches, Up/Down/Home/End/Left/Right/Enter keys, a filter box, a resizable width,
  loading, empty and no-match states, and the shared right-click menu (Open, Expand or Collapse, Expand all below,
  Collapse all, Copy category path). A setting row has the same menu with Edit setting.
- A zone that cannot be fully read in the DNS zone list is shown with its name and type and a note saying why.

### Fixed

- **The firewall modules could cut a computer off from EasyRMM.** They now guard the agents
  ([ADR-0089](docs/architecture/adr/0089-windows-firewall-management.md), [ADR-0090](docs/architecture/adr/0090-linux-firewall-management.md)).
  - **Windows:** a profile can block outbound traffic by default only after allow rules (group `EasyRMM-AgentGuard`)
    for the EasyRMM, EasyPatch and MeshCentral agents, DNS and DHCP are made; it is refused when the EasyRMM agent
    cannot be found or an outbound Block rule already names an agent program, and the old setting is put back if the
    server cannot be reached afterwards. The guard rules cannot be changed or deleted while a profile blocks outbound.
    Creating or updating an outbound Block rule that would match the agents' connection is refused.
  - **Linux:** adding a deny or reject rule that would block the agents' connection is refused. Removing a rule is
    checked: a changed rule is refused (read the rules again), and so is removing what the connection depends on in a
    chain that also drops (established/related, loopback, SSH, the server's port or address, DNS). The SSH guard
    protects every port sshd really listens on, not only 22. A refusal the computer makes is shown above the firewall.
  - Per-package coverage floors for `linuxfw` (90), `winmod/firewall` (88) and `agentreach` (95).
- **ADMX browsing crashed the page.** Choosing a category with settings for only one scope (for example Control Panel
  Display with Computer configuration) returned `items: null` and the console's error boundary replaced the page. The
  server now returns empty lists, and the console tolerates missing, nameless or odd ADMX data.
- **The DNS zone list failed on stub, conditional forwarder and secondary zones** (`PropertyNotFoundException` on
  `IsSigned`). The list and a zone's details now read every property safely.
- **Active Directory user list** pages by an account-name range on the index, builds no temporary table and holds no
  state between pages; a 20,000-account page takes a few seconds instead of about 20
  ([ADR-0075](docs/architecture/adr/0075-active-directory.md)).
- **User search** now matches last name, first name and display name (ambiguous name resolution); typed text is still
  escaped.
- **A firewall rule on a GPO with no `registry.pol`** is now stored: the edit registers the new file in the backup
  before import ([ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md)).
- **`gpo_get` showed no links** for a linked GPO; it now lists them.
- **A change right after adding or removing a link** (or deleting a GPO after unlinking) no longer needs a fresh read of
  the GPO; the link state is kept.

## [1.0.0-rc.20] - 2026-12-05

Ships with patching engine 1.13.15 (no engine change; the version moves with the release).

### Added

- **Hyper-V management, first slice.** A Hyper-V host gets a **Hyper-V** tab on its device page
  ([ADR-0099](docs/architecture/adr/0099-hyper-v-management.md), [guide](docs/operations/hyper-v.md)). This release is
  a first slice, not the whole module. It has the host overview, the virtual machine list and a VM's detail page,
  Tasks, the lifecycle actions, and Hyper-V events. The rest (creating and importing VMs, settings, checkpoints,
  disks, switches, export and move, host settings and health alerts, the VM's screen, ISO download, replication, and
  linking a guest VM to its device) is being built and is not in this release. ADR-0099 stays "Proposed, being built".
  - **Off by default.** The tab shows only for a Windows Server (2016 or later) that the agent reports with the
    Hyper-V role (the Virtual Machine Management service is installed), when the organization's **Windows modules**
    toggle for Hyper-V is on and you hold `hyperv.view`.
  - **Permissions.** `hyperv.view` and `hyperv.operate` for Technicians and above; `hyperv.manage` and
    `hyperv.destroy` for Site Administrators and above
    ([roles and permissions](docs/security/rbac.md)).
  - **Overview and virtual machines.** The host's facts and volumes, a notice for each thing that blocks the module
    (tools missing, hypervisor not running, system not supported, cluster node), the VM list with search, state
    filter, paging and the same right-click menu as the rest of the console, and a VM's Summary. Install the Hyper-V
    PowerShell tools from the console when they are missing (a typed confirm and a fresh sign-in check). A file
    browser dialog reads the host's folders.
  - **Tasks.** Long Hyper-V work (VMMS and disk jobs) is listed in Tasks and followed there, with a link from the
    toast.
  - **Lifecycle.** Start, save, pause and resume (one click); shut down and restart through the guest's Shutdown
    service, with the VM's name typed to confirm; turn off and reset (step-up, `hyperv.operate`); and delete with an
    option to delete the VM's own disk files (step-up, `hyperv.destroy`). Shut down never turns the VM off; if the
    guest cannot be asked, the answer says so and offers Turn off. Delete removes only the VM's own chain of
    differencing disks: a parent that another VM, a checkpoint or another disk uses stays, and an ISO is never
    deleted. A clustered or shielded VM is read only. A selection of VMs can be started, saved, paused or resumed at
    once.
  - **Events.** The agent reads the Hyper-V VMMS and Worker admin logs where they exist (source `windows.hyperv`,
    warnings and worse), a search preset "Hyper-V virtual machine problems", and a log detection for a crashed VM
    (`hyperv_vm_crashed`), off by default ([log collection](docs/operations/log-collection.md),
    [log detections](docs/operations/log-detections.md)).
- **Windows modules: finer control over what a change refreshes.** A module action can list the actions whose last
  reading it drops (instead of all of the module's), say how long a queued run may wait, and run a short native action
  on the quick lane ([ADR-0073](docs/architecture/adr/0073-windows-management-modules.md)). Existing modules are
  unchanged, and no action in this release uses the quick lane yet. An agent older than this release refuses a native
  job on that lane, so the first action that uses it needs a capability check first.

### Changed

- **CI runs Hyper-V for real.** GitHub's Windows runner has Hyper-V and a running Virtual Machine Management service,
  so the Windows job runs the Hyper-V scripts' shared helpers and the lifecycle scripts against it: VMs with no
  operating system are created, started, saved, paused, reset, deleted and checkpointed, with differencing disks and
  ISOs. An in-memory stand-in covers only what a runner cannot do, such as a clustered VM.

## [1.0.0-rc.19] - 2026-12-05

Ships with patching engine 1.13.14 (no engine change; the version moves with the release).

### Fixed

- **Active Directory: users in very large domains.** `user_list` now works past 10,000 accounts. When the domain
  controller refuses the sorted view (its `MaxTempTableSize` limit), the script reads the container with a plain paged
  search, sorts by account name and cuts the page after the same cursor. The 20,000 `too_many` bound is unchanged, and
  domain policy is not changed. `match` is now part of the directory filter (a prefix on account name, name or sign-in
  name, with every special character escaped), so a search no longer reads the whole container
  ([ADR-0075](docs/architecture/adr/0075-active-directory.md)).
- **Active Directory: a quiet replication pair no longer warns after 15 minutes.** A partner is late after twice its
  interval: 2 hours inside a site, twice the largest site link interval between sites. A failing link still shows as
  critical.
- **Group Policy: `pref_set` kept one character too few of a text value** on Windows Server 2025 (`one` became `on`).
  Text preferences are now read from the GPO's own `Registry.xml`, a short value is repaired, and if it still does not
  match, the entry is removed and the answer is `value_not_stored`
  ([ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md)).
- **Group Policy: the firewall rule plan answered 500 when a rule was added.** The diff of `registry.pol` held NUL
  characters, which the database refuses. It is now listed as one line per entry, and other binary files show as
  `(binary file)`.
- **Group Policy: a second change in a row answered `approval_required`, and the backups list was empty.** The server now
  keeps where a GPO is linked (for up to an hour, dropped by a change to its links or by deleting it), so a content
  change right after a change needs no new read. A GPO nobody read still needs approval, and the answer says what to
  read first. The backups list takes the domain from the controller's newest backup.
- **Event log: a saved query with `sensitive: true` read back `sensitive: false`.** The result now carries the flag.
- **DHCP failover** (`failover_create`, `failover_remove`, `failover_replicate`): when the partner refuses, the script
  purges the SYSTEM Kerberos tickets once and tries again, so a grant just made works without a manual purge
  ([ADR-0076](docs/architecture/adr/0076-server-role-modules.md)).

## [1.0.0-rc.18] - 2026-12-05

Ships with patching engine 1.13.13 (no engine change; the version moves with the release).

### Added

- **A sidebar you can resize.** On large screens, drag the main sidebar's right edge, or focus the handle and use the
  arrow keys (16 px steps), Home (icon rail) and End (widest). Double-click or Enter returns to the automatic width.
  The width is between 240 and 480 px (and at most half the window) and is kept in the browser. Narrow enough, the
  sidebar becomes an icon rail on every page: names show as tooltips, counters stay as badges, and the account and
  Sign out buttons stay. The mobile drawer is unchanged.

### Fixed

- **Group Policy results for a user.** GPOs that were filtered out (Not Applied, Empty) showed their GUID as the name.
  The result now reads the display name from the policy object in the computer's own domain, and keeps the GUID if
  that read fails.
- **Active Directory replication health.** A replication link that failed and then healed no longer keeps replication
  "critical" for hours. Only failures with a failure count above 0 count, and the oldest-failure time comes from live
  failures only ([ADR-0075](docs/architecture/adr/0075-active-directory.md)).
- **DHCP failover and the partner server.** Creating, removing or replicating a failover now answers
  `partner_access_denied` when the partner refuses this server's computer account. The message names the account
  (such as `DC1$`), the "DHCP Administrators" group and the partner, instead of "CimException". No grant action was
  added: add the account to the group with the existing Active Directory group member action
  ([ADR-0076](docs/architecture/adr/0076-server-role-modules.md)).
- **Large domains: the user list.** `user_list` uses one sorted search with a virtual list view, so a page costs about
  the page and not the whole container. The 20,000 `too_many` bound and the result shape are unchanged.
- **Stale domain controllers.** A controller that is offline and unseen for 7 days, or replaced by a same-named
  controller seen later, is marked "(stale record)" in the console, is not counted, and is never selected.

## [1.0.0-rc.17] - 2026-12-05

Ships with patching engine 1.13.12 (no engine change; the version moves with the release).

### Fixed

- **The Linux agent no longer locks `/usr/local/bin`.** Since the release that added install directory protection
  ([ADR-0084](docs/architecture/adr/0084-agent-self-recovery.md)), the agent set `/usr/local/bin` to mode 0700 on every
  Linux machine it installed or upgraded on, so only root could run programs kept there. Every Linux agent installed
  or upgraded since that release was affected. The agent now refuses to restrict shared system folders (`/`, `/bin`,
  `/sbin`, `/usr/bin`, `/usr/sbin`, `/usr/local/bin`, `/usr/local/sbin`, `/opt`). On start, an agent that finds
  `/usr/local/bin` owned by root with mode exactly 0700 sets it back to 0755, once, and logs a warning. Nothing to do
  at the host: upgrading the agent repairs the folder.
- The log collector's service no longer fails with `226/NAMESPACE` where `/var/lib/easyrmm-hardening` does not exist.
- Chocolatey uninstall also removes the dependencies the package pulled in (such as `7zip.install`).
- The registry owner reader answers within its deadline: a request with no audit subcategory (every registry prepare)
  no longer runs `gpresult`, so the answer is `none` instead of `cannot_tell`.
- Linux audit records with extra fields (`res=1` followed by `AUID="..."`) are split into fields correctly; `op` and
  `gid` are fields too.

## [1.0.0-rc.16] - 2026-12-04

Ships with patching engine 1.13.11 (no engine change; the version moves with the release).

### Upgrading from rc.15

The log store now starts with the stack, and setup makes its passwords
([guide](docs/operations/upgrading.md#upgrading-from-rc15)). The console's Upgrade and `setup.sh --upgrade` add the
three `EASYRMM_LOGS_DB_*_PASSWORD` values to `.env` and keep any already there. No step at the host.

### Added

- **Resultant Set of Policy for one user.** `group_policy.rsop_read` takes an optional `user` (`DOMAIN\name`) and
  returns the `gpresult` user scope with the same summary. The card "What applies to this computer" has a "Show one
  user instead" box ([ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md), amendment 45).
- **Two guards for the Windows scripts.** A test fails if an embedded script renames a PowerShell automatic variable,
  and a check on Windows CI fails on a command that no script defines and no role module provides.

- **Install Chocolatey** in the script library (`win.software.chocolatey-install`): runs Chocolatey's official install
  script from its fixed address over TLS 1.2, with a dry run; it does nothing where Chocolatey is already there
  ([ADR-0094](docs/architecture/adr/0094-the-built-in-script-library.md), amendment accepted by the owner).

### Changed

- **A new device queues the EasyPatch agent install when it enrolls**, by site token or by approval, on Windows and
  Linux, whether or not the organization has automatic installs. The install waits for the device's first inventory
  ([ADR-0096](docs/architecture/adr/0096-both-agents-on-every-device.md)).
- **The Linux firewall module has its own nftables table**, `inet easyrmm_fw`, and its own boot unit
  `easyrmm-fw-rules.service`. Hardening keeps `inet easyrmm`, so its undo no longer deletes the module's rules. On
  computers that ran rc.15 the rules move the next time the module runs
  ([ADR-0090](docs/architecture/adr/0090-linux-firewall-management.md),
  [ADR-0051](docs/architecture/adr/0051-hardening-linux-computers.md)).
- The log store (`logs-postgres`) is a normal Compose service, and the updater starts it without waiting for it, so a
  store that does not come up never rolls an upgrade back ([ADR-0060](docs/architecture/adr/0060-collecting-logs.md)).

### Fixed

- **Remove with a hold checks the organization first.** An id that is not an EasyRMM organization answers 404, an
  organization that is not in the patching engine answers 409 `easypatch_not_linked`; before, the update was removed
  with no hold and no audit record.
- **The registry owner reader answers in time** on a domain member that has not asked its domain controller for a
  while: where `gpresult` does not finish within its share of the time, the owners read `cannot_tell` with the reason
  `unreadable`.
- **`GET /job-runs/{id}/result` answers 409 `result_wrong_route`**, naming the right route, for a run of another kind,
  instead of 500.
- **Removing a device with its agent leaves less behind**: MeshAgent's folder goes before the Defender exclusions, the
  exclusion of a folder that is gone is removed, and the empty agent and EasyRMM folders and the hardening lock file are
  deleted (the folders at the next restart).
- **Collected logs were off on every rc.15 install** (`503 logs_unavailable` on every `/logs` and `/collected-logs`
  call). The log store now starts with the stack and `setup.sh` makes its passwords ([guide](docs/operations/log-collection.md#the-log-store)).
- **The local Group Policy scripts failed on every computer** with "$fn_LASTEXITCODE cannot be retrieved": the script
  generators renamed PowerShell's own variables. They keep them now.
- **`rsop_read` failed with "Test-DomainJoined is not recognized"**, and under strict mode on a missing XML element.
- Removing a ufw rule in the Linux firewall module removes its IPv6 twin too, and the list shows the pair as one rule.

## [1.0.0-rc.15] - 2026-12-04

Ships with patching engine 1.13.10 (no engine change; the version moves with the release).

### Added

- **A host watchdog** ([guide](docs/operations/watchdog.md),
  [ADR-0097](docs/architecture/adr/0097-the-host-watchdog.md); migration 00176). `easyrmm-updater watchdog` runs every
  minute beside the updater (`easyrmm-watchdog.timer`, installed by `setup.sh` and by upgrades). It restarts a service
  that has been unhealthy for 3 minutes (with a backoff, at most 3 times an hour, then it stops and reports), reboots a
  host whose root filesystem went read-only once the disk reads again (at most once in 6 hours, never twice for one
  failure), and checks PostgreSQL with `pg_amcheck` after an unclean stop. **Settings → Updates → Watchdog** has a
  switch for each action (all on), the last events and an optional heartbeat address that the server calls every
  minute; a recovery shows as a banner until acknowledged, with an audit record by the system and a notice through the
  notification channels.
- **Server hardware read from its management controller over Redfish**
  ([guide](docs/operations/hardware-health.md),
  [ADR-0098](docs/architecture/adr/0098-redfish-management-controller-reader.md); migrations 00184 to 00188). A site
  nominates one computer whose agent reads the site's controllers, read-only, with an account kept in the keystore
  (credential kind `bmc`, opened only for the reader and audited per opening) and the controller's certificate pinned
  on first use. Power supplies, fans, temperatures, storage, memory modules and batteries become hardware items of the
  computer; the new alert kind `server_hardware` (on, critical) holds while one fails. A controller always belongs to a
  device: one added without a computer gets an agentless server record. The site's **Server hardware** tab lists the
  controllers, their readings and event log, with **Read now** and a pin reset (step-up, audited); the linked
  computer's Hardware tab has a controller card.
- **Hardware health, the rest** ([ADR-0065](docs/architecture/adr/0065-hardware-health.md); migrations 00182 and
  00183). On Linux the NVMe self-test uses `nvme-cli` when installed; disks read through `smartctl` carry their
  self-test results; Windows `chkdsk /scan` and the memory test are read into hardware items (a volume with problems or
  a memory test with errors fails); hardware RAID controllers are read through StorCLI or PERCCLI (read-only `show`
  commands) with cards for the controller, virtual drives and drives; USB and bridged disks are asked through
  `smartctl` on Windows too. The new alert kind `raid_degraded` (on, critical) holds while an md array, a virtual drive
  or a drive fails.
- **Group Policy editing, the rest** ([guide](docs/operations/group-policy.md),
  [ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md); migration 00189):
  - preference items of Scheduled Tasks (with a task's triggers and actions), Folder Options, Power Options, Internet
    Settings, Network Options, Start Menu and Regional Options, in a file the GPO has;
  - Name Resolution Policy Table rules and connection security (IPsec) rules, on the Network policy tab;
  - a GPO's delegation: SYSTEM, Domain Admins and Enterprise Admins keep full control, and a change that leaves nobody
    able to edit or read the GPO is refused;
  - AppLocker rules (path, publisher, hash), Microsoft's default rules and each collection's enforcement mode; a change
    that would block a whole collection is refused;
  - Folder Redirection, in a GPO that already has a redirection file.
- **Compliance, the rest** ([guide](docs/operations/compliance.md),
  [ADR-0078](docs/architecture/adr/0078-compliance-engine.md),
  [ADR-0082](docs/architecture/adr/0082-endpoint-security-posture.md); migrations 00190 to 00192):
  - an organization's selected packs limit every summary, the site's Compliance card, the Devices list column and its
    filter, and the reports;
  - a **Compliance** report (one row a computer) and a **Disks** report (one row a disk) under Reports, with CSV;
  - Compliance, Defender and Backup columns and filters on the Devices list and a group's page, for whoever may view
    that module on the computer;
  - a lock-out guard of a fix (the firewall two-step, lockout exposure, a domain controller, deny-logon rights, the last
    administrator) is lifted item by item with a typed agreement, recorded on the item and the audit record;
  - new hardening settings and controls: disabling the built-in Administrator, deny-logon rights (network,
    interactive, Remote Desktop, service, batch) that add accounts and never remove one, and renaming the built-in
    Administrator and Guest to a name agreed in the fix; the script refuses a change that would lock out every
    administrator or the agent;
  - domain controller checks judged from the Active Directory module's results on the chosen controller (FSMO roles,
    services running), and a tier 3 fix for four domain controller controls through the GPO
    "EasyRMM Compliance - Domain Controllers" (sent only to the chosen controller; the Default policies are never
    written; security-template settings say where to change them in the Group Policy Management Console);
  - a tier 3 fix for `win.bitlocker.protected` that hands over to the BitLocker module (refused with no TPM; the escrow
    check runs before a job exists);
  - posture checks collected by the agent: Secure Boot, TPM, privileged accounts, insecure accounts and inactive
    accounts (Windows; the first four on Linux too);
  - the OSCAL assessment plan (`oscal-ap`), and signing of a pack's manifest (`packlint -genkey`, `-sign`, `-verify`);
  - ISO/IEC 27001 clauses 4.1 to 10.2 and the Essential Eight maturity level targets as items of their packs.
- **Collected logs and the event viewer, the rest**
  ([ADR-0060](docs/architecture/adr/0060-collecting-logs.md),
  [ADR-0068](docs/architecture/adr/0068-remote-event-viewer.md); migrations 00178 and 00179, log store 90626 to
  90629):
  - priority sources are sent first, as a stream of their own; an older agent or server works as before;
  - moving a device to another organization offers to delete its earlier collected logs after 7 days: audited, listed
    on the device's Logs tab and cancelable there, ended if the device comes back;
  - **Logging status** on the Collected logs tab: Configure logging item by item, the state of `linux.file`, and each
    source's delay, last event, count, gaps and drops;
  - **Deliveries** of a syslog destination: its last 50 batches and test messages, sent or failed;
  - the event viewer's card shows each log's use against its limit, the free space of its disk, a notice from 80% full,
    and the settings Group Policy owns; a **Trend** of each count over 30 days.
- **Scheduled tasks and bulk changes by selection**
  ([ADR-0064](docs/architecture/adr/0064-remote-powershell-management.md),
  [ADR-0067](docs/architecture/adr/0067-remote-registry-editor.md); migration 00180). A scheduled script task keeps
  its device group or tag and resolves it again at every run; a run that finds more devices than were confirmed is held
  (shown as skipped, with the reason) until the task is saved with the new number. Devices can be chosen by tag in the
  scheduled task form and the registry's bulk change. A task over 500 devices runs as jobs of at most 500 under one run.
- **Defender, Windows Backup, Active Directory and the Linux firewall**
  ([ADR-0074](docs/architecture/adr/0074-defender-management.md),
  [ADR-0077](docs/architecture/adr/0077-windows-backup.md),
  [ADR-0075](docs/architecture/adr/0075-active-directory.md),
  [ADR-0090](docs/architecture/adr/0090-linux-firewall-management.md); migration 00181):
  - Defender refuses a second scan while one is queued or running (`409 scan_running`), and a change to a setting,
    rule or exclusion that the computer's read of the last 5 minutes says a policy or Tamper Protection owns
    (`409 managed_by_policy`);
  - the Backup tab has an **Events** card (the last 7 days of Windows Server Backup's and File History's errors, never
    an event's text) and three alert kinds, all off by default: `backup_not_installed`, `backup_event_failed` and
    `file_history_failed`;
  - the server refuses an Active Directory change sent to a controller other than the one chosen for its domain
    (`409 not_chosen_controller`);
  - a user's sign-in name (UPN) and account expiry can be set, or the expiry removed, and a new user can get an expiry
    date;
  - DNS **Delete stale records now** and DHCP **Restart service** on the Server cards (tier 3, confirmed by the
    computer's name);
  - BitLocker can be turned on with a TPM and a PIN;
  - **Remove extra rules** on a Linux firewall removes the EasyRMM rules its template no longer holds: preview first,
    loopback, established and SSH rules never removed, the computer's name typed and a step-up, and an automatic revert
    after 90 seconds unless **Keep the change**.
- **The keystore and saved RDP credentials**
  ([ADR-0081](docs/architecture/adr/0081-the-keystore.md),
  [ADR-0079](docs/architecture/adr/0079-saved-rdp-credentials.md); migration 00177):
  - **Generate six words for me** in the console's setup, restore and change-protection forms, and
    `easyrmm-keystore init --generate` and `restore --generate` at the host (EFF word list, credited in
    `THIRD_PARTY_NOTICES.md`);
  - a partial restore at the host (`easyrmm-keystore restore --file FILE --versions 2,3`); Settings → Keystore names
    the versions left out and the organizations whose key reads are off until a later restore brings them back;
  - an old KEK version can be destroyed from the console once no key uses it and 30 days have passed (recovery code,
    step-up, audit), and a retired organization escrow key from the organization's Recovery keys tab;
  - a shared saved RDP credential per computer, off until an organization administrator turns it on (organization tab
    **Remote access**), with the permissions `device.rdp_credentials.use` and `device.rdp_credentials.manage_shared`; a
    person's own credential is chosen first;
  - saved RDP credentials are sealed again under the current secrets key within the hour of a key rotation.
- **Moving to a new name, the rest** ([guide](docs/operations/moving-to-a-new-name.md),
  [ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md); migrations 00173 to 00175). SAML has an entity ID
  and assertion consumer URL for each console name, confirmed by a sign-in and tested with **Test at**; every server
  hears a change to a move at once; an agent enrolled on an IP address can be asked to verify and trust the new name,
  and step 1 lists the computers that would not trust it (**Start anyway** overrides). After step 5 the old name's
  certificate is no longer renewed (unless a security key is registered under it), a confirmation that does not verify
  raises the notice `address_refused`, and step 5's card says where to get new install commands.
- **Devices list: remove or check many at once.** **Remove N devices…** removes up to 200 chosen devices, each on its
  own, after the number is typed and a step-up, with one audit record
  ([ADR-0050](docs/architecture/adr/0050-removing-a-device.md)); **Check hardening on N devices** sends one job per
  platform for a choice of Windows and Linux computers
  ([ADR-0051](docs/architecture/adr/0051-hardening-linux-computers.md)).
- **Tab completion in the script editor, for every language**
  ([ADR-0091](docs/architecture/adr/0091-script-editor-autocomplete.md)). One match is inserted; several extend to what
  they share or open the list. With nothing to complete, Tab indents and Shift+Tab outdents; Escape then Tab leaves
  the editor. Python 3 and POSIX sh have their own lists, and a script's inputs complete in each language's syntax.

### Changed

- **Downloading a run's output or a job's `output.zip` asks for the second factor** (step-up;
  [ADR-0063](docs/architecture/adr/0063-who-sees-job-output-and-arguments.md)). Reading output on the page is
  unchanged.
- **`setup.sh --upgrade` refuses to jump over a required release**: the bundle names it in `deploy/upgrade-from`
  ([ADR-0052](docs/architecture/adr/0052-the-host-updater.md)).
- **Notifications** ([ADR-0053](docs/architecture/adr/0053-one-notification-sender.md)): a webhook that answers 413
  gets the delivery split in two, once; a policy change's hold now outlasts a server restart.
- **Group Policy no longer offers to make the first preference file of a type or a GPO's first redirection**: the
  import it relies on drops such a file. The console says to make the first one in the Group Policy Management
  Console.
- **Failing RAID items count in `raid_degraded`**, not in `hardware_errors`.
- **The Quick Assist link page** gives a Windows PowerShell command to check a runner's SHA-256 beside the
  `sha256sum` one.
- **The release bundle and its checks carry the watchdog's units** beside the updater's and the requests pair.

### Fixed

- **Defender's full and custom scans could never start**: their time limits (24 and 6 hours) were above the 4 hours
  a job may have. Both are now 4 hours, and the catalog refuses a longer limit.
- **Every Group Policy edit through a backup and import failed** under strict mode, reading a property the plan leaves
  out when false.
- **The compliance fix queue looked for a domain controller under the wrong role name** (`active_directory` instead of
  `ad_ds`).
- **A log store restored from an older backup** no longer counts its unhandled matches into alerts a second time.
- **The release manifest named no required upgrade stop**: the bundle script read an empty first line of
  `scripts/release/upgrade-from`.
- **A keystore restored in place keeps its record of destroyed KEK versions**, so a destroyed version's number is
  never made again.
- **The AppLocker scripts leave no empty staging folder** under ProgramData.
- **A computer enrolled again no longer keeps its old agent running under the old identity**
  ([ADR-0050](docs/architecture/adr/0050-removing-a-device.md), amended; migration 00193). Installing over a running
  agent of the same build wrote the new enrollment but left the old process checking in as the old device, so two
  records looked alive and removing the one thought stale removed the live one.
  - A new enrollment always restarts the agent's service, and a running agent that finds its state folder naming
    another device restarts instead of checking in.
  - When two enrolled records report the same MeshAgent node, the older one is marked **Replaced** (audited as
    `device.replaced`): it never counts as online, opens no alerts and cannot take the node back. The device list and
    page say so, with a link to the newer record.
  - The removal dialog names the record (short id, enrolled, agent version, last check-in) and warns when it is the
    one checking in now and another record has the same name.
  - Removing MeshAgent ends processes still running its program from its folder and retries the delete for 15
    seconds, then reports what is left.
  - Not built: matching on a machine id as well (the agent reports none yet), so a re-enrollment is marked at the
    first heartbeat that reports a node. Proven by tests only.
- **The watchdog reboots a host whose disk cannot be written**: it takes the updater's lock on the lock file as it is,
  and makes the disk reads it waits for in one run when its count cannot be saved for the next.

### Security

- Fifteen open code-scanning alerts were read against the code; none is a vulnerability. A test now pins the
  updater's refusal of a bundle entry that would leave its folder.

## [1.0.0-rc.14] - 2026-12-03

### Added

- **Move EasyRMM to a new name, from the console, all the way**
  ([guide](docs/operations/moving-to-a-new-name.md),
  [ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md); migrations
  00160 to 00166). The EasyPatch agent has `set-server` (Linux, Windows and
  macOS) and moves with the EasyRMM agent, checking in at the new address
  first; a refused or unreachable address leaves it as it was.
  - **Step 1 waits for computers that cannot follow.** The page lists them
    with **Update these agents** and **Start anyway**; names added from the
    console are served and get a Let's Encrypt certificate, on an IP install
    and on a DNS install. Agents with a CA file reach a name through the
    system's roots too, so an agent enrolled on an address follows a move to
    a name. The page shows the `.env` lines to write and offers **Move to the
    names in .env**; `setup.sh --upgrade` warns when `.env` differs from the
    running server; release manifests can name a required upgrade stop.
  - **Step 2** takes remote access (MeshCentral, its agents and session
    links) to the new name within seconds on every server; the page lists
    computers that could not move, with the agent's reason, and says before
    the step that MeshCentral signs its Windows agents again with a new
    certificate.
  - **Step 3, single sign-on** has one redirect URI per name; a sign-in
    starts only at a name the provider has accepted, and each name's exact
    URI is shown. Authentik follows the console's names by itself, accepting
    both redirect URIs while a move is open.
  - **Step 4** sends browsers from the old console name to the new one with
    a redirect, waiting for unconfirmed providers and for people whose only
    second factor is an old key (**Redirect anyway**).
  - **Passkeys keep working at the new name.** Old keys work through the
    related origins rule, new keys are made under the new name, the sign-in
    page offers **Use a passkey from** an earlier name, and the account page
    and a reminder show keys that belong to an old name.
  - **Step 5** retires the old name once the updater's rollback window has
    passed and every computer seen in 30 days, remote access agents and
    computers waiting for approval are off it (**Remove anyway**). The old
    names then answer 421 `name_retired` with the command to move a computer
    by hand.
  - **Alerts and checks.** Platform notices open when two servers share a
    server ID (a copied data directory), when no server has a record of its
    names after an upgrade, and while the record cannot be written. The
    restore drill has a `--new-name` run
    ([drills](docs/development/drills.md)).

- **Quick Assist: a second remote engine, Direct**
  ([guide](docs/operations/quick-assist-engines.md),
  [ADR-0095](docs/architecture/adr/0095-quick-assist-remote-engines.md);
  migrations 00130 and 00131). For Windows and Linux with X11, the runner
  itself captures the screen, sends the changed parts over a WebSocket the
  server relays and takes the technician's mouse and keyboard; no second
  program is downloaded and no port is opened. The console shows it in a
  canvas that opens as soon as the user accepts, with the cursor's shape,
  several screens and high-DPI, a text clipboard (256 KB, only while the user
  allows it) and **Send a file** into the user's Downloads folder (100 MB a
  file, audited per file). While a technician is attached a red frame goes
  round every screen and a bar names who is in control, with the user's own
  **Pause** (Ctrl+Alt+P), **Clipboard** and **Files** switches. UAC prompts
  and the lock screen cannot be driven, and the consent text says so;
  Wayland is refused and uses MeshAgent. MeshAgent stays the default and the
  fallback, and **Try MeshAgent** switches a running session. The engine is
  chosen per link, per organization (`quickassist.engine.select`) and per
  platform in Settings, General; sessions show their engine and the time from
  Allow to the first picture. On the Windows 11 test computer, at 100 % and
  150 % scaling, the first picture came 1.0 to 1.15 s after the accept, and
  a 60-minute session held steady memory and about a quarter of one core.
- **Quick Assist: a 9-character link code, and more on the link page**
  ([guide](docs/operations/quick-assist.md); migration 00129). A program with
  no ticket asks for the server address and the code and trades them for the
  ticket after the user's yes. The page also offers the program without a
  ticket, a Linux fetcher (`curl -fsSL <server>/qa/<token>/run.sh | sh`, which
  checks the runner's SHA-256, runs it from a private folder and deletes it;
  amd64 and arm64) and each runner's SHA-256 with how to check it. The runner
  warns its user five minutes before a session ends by its idle or length
  limit, and a session says it cannot click UAC prompts or the lock screen.
- **The keystore is checked again after a restore, and its protection can be
  changed from the console**
  ([guide](docs/operations/keystore.md),
  [ADR-0081](docs/architecture/adr/0081-the-keystore.md); migration 00127).
  After a restore, Settings, Keystore, **Recovery keys after a restore** says
  per computer which recovery keys are fine, which must be escrowed again
  (**Ask this device**, **Ask every device**) and which cannot be opened;
  **Check every recovery key again** starts a check by hand. An open keystore
  can move between security chip, passphrase and key file with no restore,
  behind step-up and, for a passphrase keystore, the current passphrase
  (`keystore.change_protection`). Going back to an older build after changing
  the protection needs a restore from the recovery file. `make e2e-keystore`
  tests it in a browser.
- **The audit log survives a restore**
  ([guide](docs/operations/backup-restore.md),
  [ADR-0062](docs/architecture/adr/0062-the-audit-log-across-restores.md);
  migration 00128). Record ids never repeat after a restore, so they are now
  16-digit, non-consecutive numbers (a collector that keeps `id` in 32 bits
  must widen it). The server notices a restored database and records
  `audit_log.restored`; **Verify integrity** (and `restores` in
  `GET /api/v1/audit/verify`) lists every restore. New commands
  `easyrmm-server audit head`, `audit restored` and `audit stop-forwarding`.
  A missing audit identity row starts the server *restricted* instead of
  stopping it: no audit record is written, changes that need one fail with
  `audit_restricted`, forwarding is held, and Settings, Audit log offers a
  super administrator, after step-up, **Record the restore** and **Turn audit
  forwarding off** (`GET /api/v1/audit/state`, `POST /api/v1/audit/restored`).
  The updater's rollback moves the sequence too, and the backup guide's
  `pg_restore` commands use `--single-transaction` and gain the audit steps.
  Proven against real `pg_dump` and `pg_restore` on PostgreSQL 18, including
  forwarding to a collector across a restore.
- **The registry editor can change the registry**
  ([guide](docs/operations/registry-editor.md),
  [ADR-0067](docs/architecture/adr/0067-remote-registry-editor.md);
  migrations 00139 to 00141). Holders of `registry.edit` create keys, create
  and change values of every editable type and delete values and keys. The
  agent refuses a stale change, backs up first, reads the result back and
  reports before and after; the **Changes** card undoes a change from its
  backup. Protected keys need step-up and the computer's name typed, and
  there is one change at a time per computer. **Import .reg** previews a file
  against the computer and makes it as one change, putting back what it made
  if it fails. A masked value's secret is kept sealed apart from the change,
  **Reveal** needs step-up and is recorded, and **Remove data** clears a
  change's data. The edit dialog warns when Group Policy or Windows hardening
  sets the value, and the tree has a right-click menu.
- **One change on many devices: job targets by organization, site or group**
  ([ADR-0064](docs/architecture/adr/0064-remote-powershell-management.md);
  migration 00142). The server resolves the selection into the devices you
  may run on, counts those left out by reason (permission, level, no agent,
  other platform, old or silent agent, Quick Assist, development scope) and
  refuses a job whose typed number is not the number that would run
  (`selection_changed`). **Run script...** and **Change registry** are in the
  tree's right-click menu on an organization, site or group, and both
  dialogs list the devices one by one and ask for the number. The registry's
  **Change on many devices** also works from the Devices list and with a bulk
  **Import .reg**; **Undo on all** needs the number typed.
  `POST /api/v1/job-targets/preview` gives the counts.
- **Group Policy: edit administrative templates, Security Settings, firewall
  and Preferences**
  ([guide](docs/operations/group-policy.md),
  [ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md);
  migrations 00137 and 00138). A GPO's Settings now show every
  administrative-template setting as the Group Policy Management Editor does
  (from the controller's own template files, copied and only read; search and
  configured-only) and edit it as Not configured, Enabled with options or
  Disabled. Typed editors cover account, lockout and Kerberos policy, user
  rights, security options, restricted groups, services, registry and file
  permissions, the advanced audit policy and logon scripts, made by backing
  up the GPO, changing the copy and importing it (EasyRMM never writes
  SYSVOL). The firewall's rules and profiles can be edited (also by backup and
  import), and so can the items of Preferences files with item-level
  targeting, including new items and files. Each change shows what it
  changes, keeps a backup, refuses if the GPO moved, and is read back. A
  **Local policy** tab on a Windows computer outside a domain changes its
  Security Settings and registry-based policy and shows what applies to it.
  **Compare with now**, affected-computer counts and a **Modeling** tab are
  new, and areas with no editor say whether they are read-only for good or
  not built. Read-only paths ran on a real domain controller; no change was
  run on a real domain.
- **Windows hardening: server firewall, LSA protection and per-rule
  exclusions**
  ([ADR-0054](docs/architecture/adr/0054-hardening-windows-computers-and-servers.md)).
  A scheduled task, the *harvest*, collects over days what two guards need (a
  server's allowed ports for 14 days, LSA plug-in events for 7), with gaps
  and an end date, and shows them in the result and the console. The server
  firewall is applied in two steps (allow what was seen, then block); LSA
  protection starts auditing first, then turns on and says a restart is
  needed, never restarting, and `lsa-uefi-lock` is refused. The two
  reputation rules get per-rule exclusions and block only once every agent
  has restarted after them. Firewall changes need the computer's name and
  step-up. Run on the Windows 11 test computer, with the time windows
  shortened.
- **Compliance: PCI DSS, ISO/IEC 27001, Essential Eight and Cyber
  Essentials packs, and OSCAL profile and assessment results**
  ([ADR-0078](docs/architecture/adr/0078-compliance-engine.md)). PCI DSS 4.0.1
  (63 requirements), ISO/IEC 27001:2022 Annex A (93 controls), the Essential
  Eight (8 strategies, no maturity scoring) and Cyber Essentials (22 items)
  are written in EasyRMM's own words with control numbers only, mapped
  `related` to existing checks, and held for review like GDPR and CIS.
  **Download OSCAL profile** (800-171 Revision 2, CMMC Level 2 and Level 1)
  and an **Assessment results (OSCAL JSON)** export on each CMMC and 800-171
  assessment are validated against NIST's 1.2.3 schemas. A requirement whose
  old whole-requirement determination no longer counts says **Needs a
  determination per objective**, with **Copy "met" to each objective**
  (audited, overwrites nothing).
- **Compliance: Linux baselines, STIG packs and ANSSI-BP-028**
  ([ADR-0078](docs/architecture/adr/0078-compliance-engine.md),
  [ADR-0051](docs/architecture/adr/0051-hardening-linux-computers.md)). Two baselines
  cover the whole Linux control library: one for Debian and Ubuntu, one for
  RHEL, Rocky, Alma and Fedora. Each leaves out the other family's mandatory
  access control (AppArmor or SELinux), so a computer is never marked down for
  a check that cannot apply to it; the fixes keep their tier warnings and the
  typed agreement. DISA STIG packs for Ubuntu 22.04 and 24.04 and RHEL 8 and 9
  carry rule ids with EasyRMM's own titles; the rules that match an EasyRMM
  Linux control are mapped `related`, the rest say `no_check_yet`.
  ANSSI-BP-028 v2.0 (80 recommendations, 17 mapped) is added and held for
  review. New attributed sources are ComplianceAsCode/content (BSD-3-Clause)
  and ANSSI-BP-028 (Licence Ouverte 2.0), listed in the notices.
- **Event logs: search, files and trends**
  ([guide](docs/operations/event-log-search.md),
  [ADR-0068](docs/architecture/adr/0068-remote-event-viewer.md); migration
  00132 and one in the log store). Presets for common diagnostics (checked
  against Microsoft Learn), your own saved searches, counts by provider, event
  ID, level and time, archived logs listed and searched, and export of the
  events shown as CSV or JSON lines. A file of the whole filter made on the
  computer (JSON lines up to 100,000 events, or an `.evtx` with its messages,
  which needs `log.view_sensitive` and step-up) is kept 24 hours, as is a
  cleared log's backup. The tab has two modes, *On the computer* and
  *Collected* (the Collected logs tab is merged into it); a collected event
  opens on the computer with ten minutes either side, and *Events per day*
  shows the eight largest IDs over 30 days. Super administrators get a notice
  at 80 % of the files limit. **Log cleared** is a new critical alert for a
  clear made through EasyRMM and for clears made outside it (Security 1102,
  System 104) seen in collected logs; it belongs to the shared *Log cleared*
  detection policy (see Log detections below), so it can be turned off or
  adjusted. Proven on the Windows 11 test computer.
- **Log collection: Configure logging, sources, forwarding and limits**
  ([guide](docs/operations/log-collection.md),
  [ADR-0060](docs/architecture/adr/0060-collecting-logs.md); migrations in
  the 00145 to 00151 range and log store 90622 to 90625). **Configure
  logging** raises a Windows computer's audit policy (30 subcategories),
  command lines in process events, script block logging and log sizes, and on
  Linux makes the journal persistent, installs auditd where missing and
  writes `60-easyrmm-logs.rules`. Values are only raised, owners (Group
  Policy, a baseline) win, every change is recorded and put back on undo. The
  collector gets read access to each collected channel without any group, and
  the two PowerShell logs lose other readers' read right. Four agent settings
  (`logs.configure`, `logs.collect`, `logs.command_lines`,
  `logs.domain_controllers`) show as On/Off checkboxes on every Agent
  settings page; nothing is configured or collected until the server sends a
  value. `setup.sh --no-collect-logs` and `--no-configure-logging` only set
  the first value. System, Application, PowerShell 7, Sysmon, RDP and WMI
  channels and `linux.system`, `linux.av`, `linux.audit` sources are
  collected with default filters; **`logs.sources`** tunes them, adds up to
  ten custom sources and extra sensitive fields. The Windows install card
  proposes a one-day approval token and says why. Priority sources are sealed
  first and dropped last when the spool is full.
- **Log forwarding, retention and limits**
  ([guide](docs/operations/log-collection.md),
  [audit forwarding](docs/operations/audit-forwarding.md)). **Syslog
  destinations** replace audit forwarding (new page; the old routes are
  retired) and also forward device logs in order, with gaps shown and audited
  and a notice after 15 minutes of failure. An organization can have its own
  destinations (its **Logs** tab) for its own devices; addresses follow
  ADR-0053's address policy, approvals name the addresses they cover, and the
  server itself, loopback and reserved ranges are never a destination.
  Settings, **Log settings** sets retention (7 to 365 days, 30 default),
  forward-only mode and daily limits for a device and an organization, with
  usage per organization; `logs.quota_reached` is audited and noticed once a
  day. A device's logs can be purged from its **Collected logs** tab
  (`logs.purged`). The store stops before the disk fills (free-space floor,
  size cap, an organization's share past 90 %, `503 logs_full` to agents, a
  notice, a **Disk** card and a ballast file that `setup.sh` writes). Logs of
  a deleted organization or site are purged ten minutes later; orphaned logs
  are shown to super administrators and purged on request. A notice,
  *Collected logs are not being stored*, shows while the log store does not
  answer.
- **Log detections**
  ([guide](docs/operations/log-detections.md),
  [ADR-0060](docs/architecture/adr/0060-collecting-logs.md)). Eleven built-in
  detections over the collected logs (log cleared, audit policy changed,
  malware found, protection turned off, Tamper Protection blocked a change,
  privileged group changed, failed sign-ins, sudo refused, account created,
  account locked out, service installed) are alert policies of a new kind,
  **Log detection**, on or off by default as the ADR's table says. Failed
  sign-ins count by the events' own times (20 in 10 minutes by default). An
  alert counts further matches and resolves itself after 7 days with none.
  Policies are added in the console like any other, and notification rules
  can filter on the condition and the detection. EasyRMM's own changes open
  no alert: audit policy changes made by Configure logging, a hardening run
  of `audit` or `defender`, and Group Policy audit changes EasyRMM made in
  the last three hours are marked with their cause, shown as **Made by
  EasyRMM**. After a rollback the evaluator evaluates again the matches whose
  alerts the restored database lost, marks those alerts replayed and notifies
  nobody again; one server evaluates at a time.
- **The Logs page**
  ([guide](docs/operations/logs-page.md)). Search every computer you may
  read by time, organization, site, device, source, level, codes, user,
  address, process, file hash, service or task and text, with the tree on the
  left and summary lines for the Windows event IDs the console knows.
  Searches over 10 seconds run in the background, are listed in **Your
  searches** with progress and kept an hour (two at once for each person).
  CSV and JSON lines export of up to 100,000 events is audited and
  formula-safe.
- **Hardware health: history, degradation alerts, power supplies and drive
  self-tests**
  ([guide](docs/operations/hardware-health.md),
  [ADR-0065](docs/architecture/adr/0065-hardware-health.md); migrations 00133
  to 00136). History and trend charts (one sample an hour) and three alert
  kinds from them: **Disk errors rising** (on), **Disk wear rising** and
  **Battery capacity falling** (off). Power supplies, the management
  controller read in-band through Linux's IPMI device, `smartctl` for disks
  the agent cannot reach (never installed by EasyRMM) and a Windows GPU
  temperature. A disk's panel offers **Short self-test**, **Extended
  self-test** and **Show self-test log** on Linux and Windows (permission
  `disk.selftest`, recorded as `device.disk_selftest`); a scheduled task can
  **Test the drives (SMART self-test)**; and a Windows computer's **Volume
  scan and memory test** card runs `chkdsk /scan` and schedules Windows'
  Memory Diagnostic for the next restart (never restarting). A disk whose
  latest completed self-test failed is **Failing**. The Devices list gains a
  hardware column and filter, and the Device health report gains columns. The
  Hardware tab now reads by itself when opened; the **Read now** button is
  gone.
- **Patching: restart outside the patch policy, and remove-and-hold**
  ([guide](docs/operations/patching.md),
  [ADR-0030](docs/architecture/adr/0030-easypatch-connector.md)). Chosen
  devices (at most 100) can be restarted now, with a reason, a confirmation
  and a countdown for people signed in; it needs `patch.force_restart`
  (Organization administrator and up) and has its own audit record. An update
  can be removed and held in the organization in one step. Tagging many
  devices at once on the Devices page is now documented.
- **Device kind in the console**
  ([ADR-0053](docs/architecture/adr/0053-one-notification-sender.md)). A
  **Device kind...** button on the device page and in the tree row's
  right-click menu sets Server, Workstation or Work it out.
- **Slack and Teams: one alert each.** A notification rule's **single
  alerts** option sends each alert to its Slack and Teams channels as its own
  message instead of in a digest (migration 00143).
- **An alert for a missing patching agent**
  ([ADR-0096](docs/architecture/adr/0096-both-agents-on-every-device.md);
  migration 00144). `patching_agent_missing` opens when a device stays
  without a linked EasyPatch agent for 4 hours, and rules can pick it. The
  package warning now says whether the `.deb` or the `.rpm` is missing.
- **Customer documentation: pages, files, network records, custom fields
  and credentials**
  ([ADR-0066](docs/architecture/adr/0066-customer-documentation-and-assets.md); migrations 00152 to 00159 and 00169 to 00172).
  - **Documentation pages**
    ([guide](docs/operations/documentation-pages.md)). Pages in Markdown or
    plain text at an organization, a site and a device, on a new
    **Documentation** tab at each. Every save is a version (a person's saves
    within ten minutes are one), a save names the version it was made from
    and a stale one is refused with both texts shown. History with a diff,
    restore, redaction (one version or all earlier ones of chosen pages), a
    30-day trash, move between an organization and its sites, a warning on
    lines that look like passwords, keys and tokens, files hung off a page,
    search over pages, custom field values and credential names with
    excerpts, and an Organization Administrator's export of an
    organization's documentation as a ZIP.
  - **Restricted pages.** A Site Administrator or above marks a page
    restricted; row-level security hides it, its versions, files and search
    terms from everyone else, and each read of it is recorded. New permission
    `doc.view_restricted`.
  - **Files kept with a customer**
    ([guide](docs/operations/customer-files.md)). Contracts, diagrams and
    photos can be attached to an asset, a site or an organization: PDF,
    pictures, Office, OpenDocument, Visio, draw.io and text files up to
    25 MiB, checked by ending and by contents. Files are served only as
    downloads, get a thumbnail when they are PNG, JPEG or GIF, and go to a
    30-day trash. Each organization has a quota (1 GiB) and the server a
    limit (20 GiB), both changed on the Files tab by Super Administrators;
    at 80% and 100% of a quota the administrators get an email (the server's
    limit goes to the Super Administrators).
  - **Network documentation**
    ([guide](docs/operations/network-documentation.md)). VLANs, subnets
    (gateway, DNS, static or DHCP with range and server), assigned addresses
    and the provider, circuit, speed, static addresses and contract end of
    internet connections, on a new **Network** tab at organization and site.
    A subnet shows the managed devices that report an address in it.
  - **Custom fields and CSV import**
    ([guide](docs/operations/custom-fields-and-import.md)). Shared and
    per-organization custom fields (text, number, date, yes or no, choice,
    web address) on organizations, sites, contacts and assets, searchable.
    Contacts and assets import and export as CSV, with a dry run,
    row-by-row problems and nothing kept if any row is in error.
  - **Credentials**
    ([guide](docs/operations/credentials.md)). Logins, licence keys and
    Wi-Fi keys at an organization or a site, on a **Credentials** tab, their
    secrets sealed in the keystore under a key pair of its own for each
    organization. Showing or copying one needs a second factor and a
    reason, is limited (20 in ten minutes a person, 200 an hour an
    organization, with a notice to administrators) and is recorded. New
    permission `doc.credential_reveal` (Technician and above).
  - **Rotating the credential key, and an encrypted export and import.** An
    Organization Administrator (second factor) rotates an organization's
    credential key: the keystore re-seals every credential to the new key
    inside itself and checks each result, and no secret is shown. The same
    person exports an organization's credentials as one encrypted file under a
    passphrase of their own (the only way a customer's credentials leave) and
    imports such a file; a check proves the file opens before anything is
    written, and it also restores into another organization. Each is
    recorded, and the export counts against the keystore's own limits. See the
    **Key and export** card on the Credentials tab.
  - **A second person approves a credential export** where the
    organization's two-person rule is on: another recovery-key approver, with a
    step-up, approves or denies the request, and an approval is spent once
    within an hour.
  - **Deleting an organization or a site** counts its credentials and
    references in the confirmation it asks for, and **asset files** are in the
    documentation export's ZIP beside their site's files.
  - **Password manager references.** Where a secret is kept, never the secret
    (1Password, Bitwarden, Dashlane, Devolutions, Keeper, KeePass, LastPass,
    Passbolt or another), at an organization or a site, linked to assets,
    found by name, on the Credentials tab; the secret warning offers to add
    one instead.
  - **Organization and site notes are pages.** Each existing note was copied
    into a plain-text page titled *Notes*, and the notes columns are gone. The
    organization list shows the primary contact where it showed notes.
  - **Pages link to assets.** A card on each page lists and changes the assets
    it is about, each asset lists its pages, and the documentation export's
    manifest names them.
  - **Page saves go to 110% of the quota.** Uploads stop at 100%; the server's
    overall limit holds back files only, never pages.
  - **The secret warning covers more fields.** Contacts' notes, places' names,
    assets' notes and references' notes, in the console and the API and in
    CSV imports (rows with such lines are problems unless a box is checked).
    A line saved anyway is not raised again.
  - **Upgrade note for API users.** `notes` is no longer a field of
    `/api/v1/organizations` or `/api/v1/sites`, and sending it is refused as
    an unknown field; read and write the *Notes* page instead.

- **Upgrade EasyRMM from the console: Settings > Updates**
  ([guide](docs/operations/updater.md),
  [ADR-0052](docs/architecture/adr/0052-the-host-updater.md); migrations
  00167 and 00168). The tab (formerly Deployment) lists the channel's newest
  verified releases with their release notes and offers **Upgrade to vX**,
  **Check now** and, for 24 hours after an upgrade, **Roll back**. It follows
  the attempt (step N of 7, the result, or a waiting or refused request with
  its reason). An upgrade and a rollback need a step-up and write an audit
  record; the host updater carries them out.

- **No step of the job key incident guide is a host step any more**
  ([guide](docs/operations/job-key-incident.md),
  [ADR-0057](docs/architecture/adr/0057-rotating-the-job-key.md)). Settings >
  Job key has a **Devices** card (counts by state, offline counts, a list per
  state), a **Signing key** card on a device's page with the `trust-key`
  command and **Open terminal**, a **MeshCentral's keys** card (replace,
  finish, roll back, apply again), a **Certificate authority** card (make a
  new authority, ask the agents again, switch, roll back, finish) and a
  **Patching engine's credentials** card (replace the statements key and the
  engine's key ring, roll back, finish). Each change needs a step-up and
  writes an audit record.
  - **The EasyPatch agent follows the authority** the engine's address is
    served with, and the card counts agents on the old and the new authority.
  - **Finishing removes the old authority** from every agent that lists it,
    only when every target chain still verifies without it; the card counts
    who still lists it and can ask again.
  - The job key drill (`scripts/drill/job-key.sh`) covers all of it end to end
    with a real agent ([drills](docs/development/drills.md)).

### Changed

- **A Linux baseline only scans its own family.** A Debian and Ubuntu or RHEL
  family profile scans the Linux computers of that family; a computer whose
  family cannot be told is scanned. When no chosen computer fits, the scan is
  refused and says which family the profile is for
  ([ADR-0078](docs/architecture/adr/0078-compliance-engine.md)).
- **Forgetting a job key waits for the devices.** The server refuses to forget
  a key while a device trusts it and has not reported the newest key yet (or
  never reported), and says how many; the console offers **Forget it anyway**,
  the host `job-key forget --strand-devices`.
- **Roll back is refused, and greyed out with the reason,** when agents moved
  to a job key, name or certificate authority made after the backup; the
  host's `easyrmm-updater rollback --strand-agents` overrides it and records
  what it strands.
- **A rollback waits for other servers and takes the database's locks**
  ([ADR-0052](docs/architecture/adr/0052-the-host-updater.md)). Once the
  updater holds the server it waits up to 30 seconds for every other server
  sharing the database (seen in the last two minutes) to report that it is
  held, and refuses while one, or a server from before the job key ring, is
  not. It then reads the guards' values inside the job key ring's and the
  name move's locks, so a change under way cannot slip past them.

- **One Repair button everywhere**
  ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md)).
  **Repair** is in the device row's menu on every tree, and its dialog stays
  open and shows each step and its result live (the EasyPatch install or link
  check and every repair started). The device page shows the same list and
  its three per-agent cards are gone.
- **Windows hardening undo removes the registry keys apply created** once
  they are empty (an apply made before this upgrade did not record them, so
  its empty keys stay), and LSA protection is refused while a kernel debugger
  is on, unless `lsa-unaudited` is given.
- **Network devices are out of scope.** Switches, routers and firewall
  appliances will not be baselined or managed in this project; network-device
  baselines are removed from the roadmap and the compliance requirement plan.

- **ADR-0060 no longer promises counts while collection is off.** Turning
  collection off removes the collector, so there is nothing to count; the
  ADR's amendments record this and the built logs design.
- **The event viewer's log-cleared worker and table are folded into the log
  detections evaluator.** One table now holds every detection's matches, kept
  30 days after they are handled; a log cleared still opens an alert for each
  clear and names who cleared it.
- **Custom field values are set through each record's own `PATCH`; the old
  `PUT /custom-field-values` route is gone** (upgrade note for API users;
  `GET` stays). Deleting a site or an organization now confirms its files,
  VLANs, subnets, addresses and pages with the rest of its documentation.
- **A device's sections are a column beside the page.** Overview, Hardware,
  Software, Patches, Logs and the rest are now a vertical column between the
  main sidebar and the page, with the device's name and online state at the top,
  instead of a tab bar across the page. The column stays on every section of
  the device. On narrow screens a **Section** picker at the top of the page
  replaces it. Links, reload and Back keep working as before.

### Fixed

- **Forgetting the compromised job keys right after an incident rotation could
  strand agents.** An agent that had not yet received the new key was left
  trusting only a key the server no longer signed with, so every job was
  refused until each agent was re-pinned by hand. Forgetting now waits for the
  agents, and the operations guide says so.
- **A trust widening that rewrote a CA file at the same path was never loaded
  by the running agent,** and the agent reported the authorities it loaded at
  start, not at each heartbeat.
- **Two flaky CI tests are fixed** (the AIDE baseline wait in the VM tests and
  the Rocky Linux 8 container check-in).

- **A certificate for a name without DNS credentials could not be ordered or
  renewed** (rc.10 and later): the DNS solver made DNS-01 the only
  challenge. A name whose zone has no credentials is ordered over HTTP-01 or
  TLS-ALPN-01 again.
- The self-check of an added name asks the public URL's port, the port the
  added names are served on, not 443.
- The address policy's view of the computer (interfaces, routes, names) is
  refreshed every minute; it was read once at start.
- Found on a real domain controller: a Group Policy object's sites are read correctly, the registry editor's key list answers for a key that does not exist, the Print Server role is detected from the installed role service (not from a running spooler), and a DHCP server's authorization is read from Active Directory.
- **A secret typed for a masked registry value was kept in clear in the
  change's input.** It now moves into the masked store when the change is
  created, and only the signed delivery carries it.
- **The Group Policy "affected computers" count failed on a real domain
  controller** when sites were listed over WinRM.
- **Windows hardening: two defects in the first apply.** Every apply was
  refused as check only, and the manifest could not be saved on Windows
  PowerShell 5.1.
- **Quick Assist Direct: four defects found by running it.** A file chunk or
  clipboard text ended the stream, a Windows call could fail with an access
  violation on the first picture, a streaming session ended as "idle" after
  30 minutes however busy the technician was, and **Try MeshAgent** is now
  asked up to four times when the server says "try later".
- **The audit list's `before` cursor failed for ids over 2^31**, and
  `audit stop-forwarding` failed on a restore into a new cluster.
- **Alerts with no policy (the compliance kinds) were resolved as
  "policy_deleted"** by the monitoring reconcile step; they are now left
  alone.
- **Removing the EasyPatch agent on Windows left its folders.** It now
  deletes its data folder under ProgramData and its program folder, and the
  install-time Defender script uses the native Program Files root (patching
  engine 1.13.9).

## [1.0.0-rc.13] - 2026-12-03

### Added

- **A library of built-in scripts**
  ([guide](docs/operations/scripts-and-jobs.md#the-built-in-library),
  [ADR-0094](docs/architecture/adr/0094-the-built-in-script-library.md)).
  EasyRMM now comes with 211 scripts for everyday administration (169 for
  Windows in 15 categories, 42 for Linux in 11; the
  [catalog](docs/operations/script-library.md) lists them all), listed on the
  Scripts page with your own and marked **Built-in**. Each was written for
  EasyRMM, runs as the agent does (SYSTEM or root, no prompts), says what it
  found on a last `Result:` line and exits 1 when something needs a look;
  a script that changes something has a dry run, and none downloads code,
  turns protection off, reads secrets, clears logs or changes disks. Every
  Windows script ran on a Windows 11 computer and every Linux script on
  Debian 13 and Rocky Linux 9 before release. They are starred and
  run like any other shared script, from a script's page, a device's page
  and the tree's **Run script** menu. Nobody can edit or delete one;
  **Duplicate**, new on every script's page, opens the new-script form
  filled in with the script's text, shell, timeout, description and
  category, to save as a script of your own. The server brings the built-in
  scripts in line with its version each time it starts, keeping each
  script's stars and every job's own copy of what it ran, and records what
  it added, updated and removed in the audit log (`script.builtin_sync`).
  A scheduled task that runs a built-in script keeps running across an
  upgrade that changes the script: the upgrade moves the task's pin to the
  new text (a task already flagged **Script changed** stays flagged).
- **One way to choose a script, in groups, narrowed by typing**
  ([guide](docs/operations/scripts-and-jobs.md#choosing-a-script)). The Run
  dialog on a device's page, a scheduled task's form and an automation's
  **Run script** step now list scripts in groups (your favourites, then by
  category, then those without one), with a field to narrow the list by
  typing, and say of the chosen script what it does and takes. The
  scheduled-task form and the automation step offered an organization's own
  scripts only; they now offer the shared ones too, built-in or your own.
- **Filters and categories on the Scripts page.** Beside the search and the
  library, the list narrows by **Source** (built-in or yours), **Category**
  and **Platform** (Windows or Linux, from the shell), and the filters are
  part of the page's address. A script of your own can be given a category
  from the same list. A script's description is shown with its paragraphs
  and line breaks on its page and in the Run dialog, and a list of
  arguments as a list. In the API a script has `builtin` and `category`,
  `GET /api/v1/scripts` takes `?source=builtin|custom` and
  `?category=<name>`, `GET /api/v1/script-categories` lists the categories,
  and changing or deleting a built-in script answers `409 builtin_script`
  (migration 00121).
- **Automations: device triggers now fire**
  ([ADR-0093](docs/architecture/adr/0093-visual-automation-engine.md)).
  `device_added` (enrollment, an approved request), `device_removed`
  (removal, a confirmed uninstall), `device_offline` (an agent missed three
  check-ins, announced once) and `device_online` (the first check-in after an
  offline announcement) start workflows. The "Not firing yet" warning in the
  builder is gone; each device trigger says when it starts. Quick Assist
  devices, MeshCentral-only devices and duplicate-device merges raise none
  (migration 00122).
- **Quick Assist: each session's Details show the time of every step of its
  start**, to measure the wait from Allow to a usable session
  ([ADR-0080](docs/architecture/adr/0080-quick-assist.md); migration 00123).
- **Both agents on every device**
  ([ADR-0096](docs/architecture/adr/0096-both-agents-on-every-device.md)).
  Each device shows whether it has its EasyPatch agent, linked to it (linked,
  not linked, installing, install failed, missing, not applicable), on its
  page and as a *Patching agent* column and a *Both agents* filter on the
  Devices list. The one **Repair** button also installs a missing EasyPatch
  agent or has its link checked again. A warning across the console appears
  when the patching engine has no agent package for a platform and processor
  that devices run. An install that succeeded but left no agent is queued
  again an hour later; a manual install no longer accepts a Quick Assist
  computer.
- **Hardware health beyond disks**
  ([guide](docs/operations/hardware-health.md),
  [ADR-0065](docs/architecture/adr/0065-hardware-health.md), migration
  00125). The agent now reports memory modules and the motherboard, batteries
  (wear, cycles, charge), memory error counters (Linux), Windows hardware
  error events, temperatures, fans, throttle counters and Linux software RAID
  arrays. The server judges them and shows them on the device's Hardware
  tab, with two alert kinds: `hardware_errors` (on by default) and `battery`
  (off). Only the latest reading is kept. Module and board details, without
  serial numbers, now reach the server. Only a virtual machine's reader has
  run on real systems; nothing has read a failing battery or ECC error.
- **Slack and Microsoft Teams notification channels**
  ([ADR-0053](docs/architecture/adr/0053-one-notification-sender.md),
  migration 00124). Add, edit, test, turn off, delete, share and approve them
  like the other channels, for the platform or one organization. Slack gets a
  Block Kit message and Teams an Adaptive Card (Workflows webhook). The
  address is a secret: sealed, never shown again. Retired Office 365
  connector addresses are refused with a sentence that says so.
- **Settings > Job key** (super administrators): the key ring, the rotation
  under way with how many agents report the new key, and Start, Finish,
  Forget, Recover and Replace lost, each behind the console's step-up
  ([ADR-0057](docs/architecture/adr/0057-rotating-the-job-key.md)).
- **Linux hardening can be applied and undone from the console**, on the
  device's Hardening tab, laid out like the Windows tab
  ([ADR-0051](docs/architecture/adr/0051-hardening-linux-computers.md)).
- **A device's suppressed alerts are listed on its page**, each with
  **Allow again**.
- **Windows hardening applies and undoes more**
  ([ADR-0054](docs/architecture/adr/0054-hardening-windows-computers-and-servers.md)):
  the firewall's logging, state and default inbound action, Defender
  preferences and SmartScreen, attack surface reduction rules, Windows
  features, and four custom settings (UAC, Remote Desktop's NLA and
  encryption level, the Print Spooler). They were report-only. Undo restores
  the exact before-state; Defender and attack surface reduction are only
  made stronger. Run on the Windows 11 test computer only.
- **Server roles, completed**
  ([ADR-0076](docs/architecture/adr/0076-server-role-modules.md)). DNS:
  forwarders, scavenging, zone-transfer policy, replication scope, cache
  clear, zone reload and service restart. DHCP: failover shown, created,
  broken and replicated. File shares: per-share NTFS entries (add or remove,
  behind a second factor, one edit at a time per computer) and FSRM quotas
  and templates. Print: default sides, paper size and colour, and renaming a
  printer. The certificate authority check gains ESC5. New alert kinds with
  default policies: `dns_zone_deleted`, `dns_forwarders_changed`,
  `share_changed`, `fsrm_quota_high`, `ca_certificate_revoked` and
  `print_spooler_errors`. Read paths ran on a real domain controller; every
  change path is proven by tests only.
- **Compliance: more framework packs**
  ([ADR-0078](docs/architecture/adr/0078-compliance-engine.md)). NIST SP
  800-53 Rev. 5 (177 base controls), the NIST Cybersecurity Framework 2.0
  (106 subcategories) and SOC 2 (38 criteria, held for review like GDPR and
  CIS). The 297 assessment objectives of NIST SP 800-171A are in the 800-171
  and CMMC Level 2 packs. OSCAL moves to 1.2.3, with **Download OSCAL
  catalog**. **Keeping records** sets how long results are kept (6 years by
  default); older results can be removed after a confirmation and a step-up,
  and the removal is audited. The security score shows on the organization,
  site, device and framework.
- **Event logs: change and clear**
  ([ADR-0068](docs/architecture/adr/0068-remote-event-viewer.md), migration
  00126). On the Event logs tab, the Manage card changes a Windows log's size,
  full behaviour and on/off state, undoes a change, and clears a log (saved
  to a file on the computer first, kept 30 days; the log's name is typed).
  Needs `eventlog.manage`; the Security log needs `eventlog.clear_security`.
  Every change asks for step-up and is recorded.
- **Group Policy: edit registry-based settings**
  ([ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md)).
  A GPO's Settings lists the values under a registry key and sets, changes or
  returns to Not Configured a policy, and sets or removes a preference, using
  Microsoft's `Set-GPRegistryValue` family only. Each change backs up the
  GPO, refuses if the GPO changed since it was read, asks for a reason and a
  second factor, goes to a second administrator for a Default policy or a
  GPO linked at the domain root, the Domain Controllers OU or a site, and
  records before and after. Never run on a real domain.
- **Scripts: a Favourites only filter** beside Source, Category and Platform,
  kept in the address (`?favorite=true`).
- **Quick Assist: a session's MeshAgent must carry the session's tag.** A node
  that claims a session it does not belong to is refused and audited
  (`quickassist.session.node_refused`), never removed. When a session's
  MeshAgent disconnects or reconnects, the console is told at once and the
  session says "Remote tools disconnected".

### Changed

- **A script's name is unique among your own scripts only.** A built-in
  script may have the name of one of yours, and two built-in scripts share a
  name when one is for Windows and one for Linux; the list shows each
  script's shell.
- **A scheduled task whose script is gone says so.** A task outlives the
  script it runs. It used to be flagged *Script changed*, with an offer to
  run "its current version"; it now says **Script no longer exists**, in the
  list, in its form and in each failed run, and asks for another script. A
  task has `scriptMissing` in the API.
- **Automations: a run waiting in a delay survives a server restart.** It is
  stored as a `waiting` execution and resumed within a minute of its time, on
  one server only; a delay can end up to a minute late. History shows such
  runs as "waiting". There is no "create ticket" action, and none is offered:
  EasyRMM has no ticket system (the ADR now says so; mail to a PSA's inbox is
  the **Send email** action).
- **Quick Assist: an ended session leaves the Active list at once** and shows
  under Ended while the computer cleans up; the console is told by a
  WebSocket push instead of waiting for its 3-second request. The runner asks
  every second, not every 20, while it waits for the technician, and looks
  for MeshAgent's id every 250 ms.

### Fixed

- **Test debts paid.** Coverage floors lowered to ship earlier candidates are
  raised again (reports, sign-in with SAML and OIDC, inventory, alerts, TLS and
  DNS challenges, the engine connector, the agent client, event rules, server
  commands), each with tests of real behaviour. Three flaky tests no longer
  fail under load (certificate renewal, the Windows event reader, the console's
  Directory tab). The DNS challenge settings take a provider hook so they are
  tested without a network.

- **A filter changed right after another could undo the first.** On pages
  that keep their filters in the address, a second change made before the
  page had shown the first was built on the address from before both.
- **MeshCentral's database no longer grows without bound.** History expires
  after 1 to 7 days (`dbExpire`), and a users list from an agent is
  de-duplicated (and ignored if over 500 different names) by a start-script
  preload. One node on a real host had grown a 97 MB database from a
  single record. Existing data shrinks on the first restart after the
  upgrade. See [remote access](docs/operations/remote-access.md).
- **The first check-ins after the patching engine started failed with HTTP
  500.** Every agent request with a body failed until something else had used
  the engine's JSON options; the first check-in after a host upgrade now
  succeeds (patching engine 1.13.8).

## [1.0.0-rc.12] - 2026-12-02

### Fixed

- **A Windows agent could stay down for half an hour after an update.** On a
  computer that is stalled at the moment Windows starts the agent's service
  again (seen on one where Windows' own services could not start either, for
  a quarter of an hour), the new process does not answer within the 30
  seconds Windows allows. Windows then gives the start up and never tries
  again, so the agent was down until the server's repair reached it through
  the EasyPatch agent, 35 minutes later. A scheduled task, `EasyRMM start
  EasyRMMAgent`, now starts the service whenever it is found stopped: every
  5 minutes and 3 minutes after the computer starts, as SYSTEM, running
  Windows' own `sc.exe`. It is registered at install, at a repair and each
  time the service starts, and removed with the agent. To keep the agent
  stopped on purpose, disable its service
  ([ADR-0084](docs/architecture/adr/0084-agent-self-recovery.md), amended;
  [what is installed](docs/deployment/agents.md#what-is-installed)). The
  update *to* this release is still restarted without the task.

## [1.0.0-rc.11] - 2026-12-02

1.0.0-rc.10 was tagged on 2026-12-01 and never published: its release build
stopped at the scan of the patching engine's image (see Security). This
release is what it held, with that fixed.

### Security

- **The patching engine's image takes OpenSSL from Alpine when it is built.**
  Its base image, Microsoft's ASP.NET runtime on Alpine 3.24, still carried
  OpenSSL 3.5.9-r0 on 2026-12-02, after CVE-2026-124709 (HIGH: a memory leak
  in QUIC stream handling that can be used to exhaust memory) was fixed in
  3.5.9-r2. The image now brings `libcrypto3` and `libssl3` up to what Alpine
  3.24 has at build time (3.5.10-r0 in this release) instead of waiting for
  the base image to be rebuilt. The image holds no QUIC library for .NET
  (`libmsquic`) and the engine serves no HTTP/3, so the released 1.13.4
  image is not known to be exploitable through it; the release scan stops on
  any fixable HIGH or CRITICAL finding all the same.
  The EasyRMM server image has no OpenSSL in it and was not affected.

### Changed

- **The same right-click menu on every section's tree.** **Quick connect**,
  as the button on a device's row and as an item of its menu, was offered on
  the Devices section's tree only. It is now on the tree in Alerts, Scripts,
  Jobs, Patching and Organizations too, so a device's menu (Run script, Move
  to…, Quick connect) is the same wherever the tree is shown
  ([ADR-0021](docs/architecture/adr/0021-console-navigation.md), amended).
- **Run script in a device's menu shows the run's output in a card.** A
  script started from the tree's right-click menu used to end in a toast
  with a link to the job. A card now opens with what that run prints and
  nothing else: live while the script runs, then its whole output, with copy
  and download. Its title names the script and the device, with the status
  and exit code under it. Only a run started from that menu opens the card
  ([guide](docs/operations/scripts-and-jobs.md#favourite-scripts-and-run-script)).

## [1.0.0-rc.9] - 2026-12-01

### Added

- **Favourite scripts, and Run script in a device's menu**
  ([guide](docs/operations/scripts-and-jobs.md#favourite-scripts-and-run-script)).
  A star beside each script, in the library and on the script's page, adds it
  to your own favourites. Right-click a device in the navigation tree, or press
  Shift+F10 on it, and **Run script** lists your favourites that can run there;
  choosing one starts it at once, with a toast that links to the job. Where the
  Run dialog would show you something first (a PowerShell 7 script on a device
  without it, a script that installs updates itself) the dialog opens instead.
  An offline device queues the job, as the dialog does. The item is hidden for
  devices you may not run scripts on. New `PUT` and `DELETE`
  `/api/v1/scripts/{id}/favorite`, a `favorite` flag on each script and
  `?favorite=true` on the list (migration 00118).
- **The full output of a script run, on the Scripts page.** A script run
  now keeps up to 3 MiB of each of standard output and standard error
  (it kept 256 KiB), cut in the middle with a line saying how many bytes
  were left out. Choose a device on the Scripts page (Library, site, then
  Device) to see its script runs, newest first, with who started each,
  when, its status, exit code and duration. Open a run to read its
  output, live while it runs, with copy and download. Output is read
  only when a run is opened, by those who may read job output, and each
  read is recorded as before. A device with an older agent keeps 256 KiB
  until it updates
  ([ADR-0064](docs/architecture/adr/0064-remote-powershell-management.md),
  amended).

### Fixed

- **A patching agent that was gone, or left at an earlier version, could not
  be repaired.** Every repair ended with "The patching engine no longer
  offers version X of the EasyPatch agent", because the engine hosts its own
  version's packages only and a repair reinstalled nothing but the version
  installed. A repair now installs the engine's version where the program is
  gone or its version is no longer hosted, keeping the agent's enrollment
  and never putting in an older version
  ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md),
  amended; [the guide](docs/operations/remote-access.md)). This is the state
  a restart of the computer in the middle of the patching agent's own update
  leaves: its service is gone and the old version is no longer offered. The
  EasyRMM agent on the device must be 1.0.0-rc.9 or later, which it updates
  itself to; until then the repair says so.
- **The "Remote access may still be installed on removed devices" banner could not
  be cleared** ([ADR-0071](docs/architecture/adr/0071-our-meshagent-alongside-others.md),
  amended). A removed device whose agent was off stayed listed for 90 days
  unless that agent came back. Each listed device can now be settled in
  **Devices**: **Remote access was removed** (you removed it from the computer)
  or **Dismiss** (you accept that it may stay), for one device or all of them,
  with who and when recorded and audited. A device also leaves the list at once
  when the computer is enrolled again with the same MeshAgent. Nothing else
  clears it by itself: EasyRMM removes the node of a removed Windows device from
  MeshCentral itself, so a missing node says nothing about the computer.

## [1.0.0-rc.8] - 2026-12-01

### Added

- **One recovery file for the keystore, and restoring from it**
  ([ADR-0081](docs/architecture/adr/0081-the-keystore.md), amended;
  [the guide](docs/operations/keystore.md#restoring)).
  - **The recovery file.** Setting the keystore up now offers **Download the
    recovery file**: one file with the recovery code and every key version's
    bundle in it, which alone restores the keystore. Your browser makes it;
    the keystore gives the bundles and never the code. Keeping the code and
    the bundle apart is still offered beside it. **Download the recovery
    file** on the Keystore page makes it later, from the code typed and
    checked.
  - **Restore.** A keystore is given its keys back under **Settings →
    Keystore**: on a server that replaces one whose keystore was set up
    (**Restore from a recovery file**, after the database backup is
    restored), and where a keystore cannot open because its passphrase is
    lost or its TPM refuses (**Restore with the recovery code**, which sets a
    new protection). At the host: `easyrmm-keystore restore`.

### Fixed

- **A recovery bundle and the recovery code could not restore a keystore on
  another server.** The code is stretched with a salt that was kept in the
  keystore's state on the server only, so with the server gone the two opened
  nothing. Bundles and the recovery file now carry the salt. **Bundles
  downloaded with 1.0.0-rc.6 or rc.7 do not**: after upgrading, download the
  recovery file, or the bundles again.
- A keystore whose passphrase was lost could not be opened again by any
  means. The recovery code now does (see Restore above).

## [1.0.0-rc.7] - 2026-11-30

### Changed

- **Finishing the keystore's setup no longer asks for the recovery code to be
  typed back** ([ADR-0081](docs/architecture/adr/0081-the-keystore.md),
  amended). The keystore opens a new recovery bundle with its code itself when
  it makes them, so setting up is two steps: choose the protection, then save
  the code, download the bundle and press **Finish setting up**. The keystore
  finishes only once the bundle has been downloaded. A new key version is put
  to use the same way (**Start using version N**). **Check the recovery
  code** types the code back against a bundle at any time, for the proof that
  the code that was saved is the right one; nothing else shows a code that was
  written down wrong before it is needed. A keystore that 1.0.0-rc.6 set up
  and left unfinished asks for the code once.

### Fixed

- **Leaving the Keystore tab lost a setup under way.** A setup that had shown
  its recovery code was kept only while the tab was on the page, so going to
  another settings tab and back showed "The keystore's setup is not finished"
  with the code gone. The setup is now kept for as long as the console is
  loaded, for the administrator who started it only, and comes back at the
  step it was at; the browser asks before a reload or a closed page discards
  it. The step also says what **Continue** waits for (the bundle's download,
  then the tick), and the bundle's download no longer withdraws the file a
  moment after offering it.

## [1.0.0-rc.6] - 2026-11-30

### Changed

- **The keystore is set up and kept in the console, with no command at the
  host** ([ADR-0081](docs/architecture/adr/0081-the-keystore.md), amended;
  [the guide](docs/operations/keystore.md)). Under **Settings → Keystore** a
  platform administrator, after a step-up, chooses how the keystore's key is
  protected (the server's TPM where it has one, a passphrase, or a key file),
  saves the recovery code and downloads the recovery bundle, and proves the
  recovery. The same page finishes a setup that was left before its proof,
  starts one over when its code was lost (only while the keystore has
  protected nothing), opens a passphrase keystore after a restart, makes a
  new key version and offers each version's bundle again. Every one is
  audited without the passphrase or the code, and the keystore counts wrong
  passphrases and codes. The console's messages no longer send anyone to
  `easyrmm-keystore` at the host.

### Security

- Setting the keystore up in the console means its passphrase and recovery
  code pass through the EasyRMM server once. The server stores neither. To
  keep them at the host as before, set `EASYRMM_KEYSTORE_CONSOLE_SETUP=off`
  in `deploy/.env`: the keystore then refuses every console operation and
  `./scripts/easyrmm-keystore` is the only way.
- The console's first keystore operations took the recovery bundle's path
  from the browser and asked for no step-up. A bundle is now named by its
  key version and read by the keystore itself, and each operation needs a
  step-up.

### Fixed

- **The keystore's setup in the console lost the recovery code.** The page
  showed the setup only while the keystore was not initialised, so the code
  disappeared as soon as the keystore answered, before it could be saved or
  proved, and the unfinished setup could only be completed at the host. A
  setup under way now stays on the page until it is finished.

- **An agent update on Windows took effect only at the third attempt**
  ([ADR-0084](docs/architecture/adr/0084-agent-self-recovery.md), amended).
  An update ends the agent's service with an error so that Windows starts it
  again with the new build. Since the service's recovery runs the recovery
  copy's `repair-install` after its first two failures in 24 hours, Windows
  answered an update's restart by putting the previous build back, and the
  agent reported "The update did not take effect: the previous build started
  again." The repair now leaves the build an unconfirmed update put in
  place, once, and starts it; when it is asked again for the same update,
  the new build stopped before it reached the server, and the previous build
  goes back and says so. Updates from an agent with this fix take effect at
  the first attempt. The update *to* the first version with it can still fail
  up to twice on a computer, because the repair that runs is the one of the
  version being replaced; the server's later attempts bring it through.

## [1.0.0-rc.5] - 2026-11-30

### Added

- **Windows Firewall management**
  ([ADR-0089](docs/architecture/adr/0089-windows-firewall-management.md)).
  Non-role winmod module: status, rules CRUD, profile settings, drift
  detection, firewall templates and presets. PowerShell scripts pinned by
  SHA-256 using the NetSecurity module. Migration 00114.

- **Linux Firewall management**
  ([ADR-0090](docs/architecture/adr/0090-linux-firewall-management.md)).
  Manages ufw, nftables, iptables and firewalld from the console.
  Detection, rule listing, add/remove with SSH safety guard, templates
  with drift detection. Native job kind for async script execution.
  Migration 00115.

- **Script editor autocomplete**
  ([ADR-0091](docs/architecture/adr/0091-script-editor-autocomplete.md)).
  Textarea-based autocomplete with bundled PowerShell, Bash and cmd word
  lists. Typing 2+ characters or Ctrl+Space opens the completion list;
  Tab accepts, arrow keys navigate, Escape closes.

- **Private software package upload and deployment**
  ([ADR-0092](docs/architecture/adr/0092-private-software-installers.md)).
  Upload MSI, EXE, DEB, RPM packages to the catalog as a private source.
  Streaming upload with SHA-256 verification, 500 MB limit, file signature
  checks. Agent downloads and installs with native job kind. Migration 00116.

- **Visual automation engine**
  ([ADR-0093](docs/architecture/adr/0093-visual-automation-engine.md)).
  Drag-and-drop workflow builder with triggers (alert, schedule, manual,
  device events), conditions, and actions (run script, send notification,
  suppress alert, add/remove tag, delay). Graph validation, cron scheduler,
  execution recording and audit. Migration 00117.

### Added (from integration/2026-11)

- **Move an agent between a server's addresses by hand**
  ([ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md), slice 1).
  `easyrmm-agent set-server https://rmm.example.com` asks the address to
  confirm itself with a signature by a job key the agent trusts, over the
  agent's own request, and only then makes it the agent's server; `install`
  run again on an enrolled computer does the same for an address it was not
  given before, and succeeds quietly for one the agent moved from. An agent
  whose server has not answered for an hour goes back to the address it
  moved from if that confirms itself. The server answers the check on
  `/api/agent/v1/address` for the addresses it serves agents on, takes the
  agent's reports on `/api/agent/v1/move` and audits them. Nothing moves
  agents by itself yet.

- **A record of the names each server's `.env` gives it**
  ([ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md), slice 1).
  Each server keeps a random ID in its data directory and records its
  `EASYRMM_PUBLIC_URL` and `EASYRMM_MESH_PUBLIC_URL` pair under it, at every
  start and hourly (migration 00102). Nothing acts on it yet; the release that
  moves agents starts from it.

- **Repair the EasyRMM agent through patching**
  ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md),
  slice R3). When the EasyRMM agent is silent while the EasyPatch agent
  checks in, EasyRMM has the EasyPatch agent restart it and, if it stays
  silent, repair it from its recovery copy: after 15 minutes of silence,
  then 30 more, under the limits of the other automatic repairs. **Repair
  EasyRMM agent through patching** (with `patch.manage`) does the same by
  hand. The patching engine has two new job types, `RepairCompanion`
  (a fixed target and step, never a command) and `CollectLogs`, sent only to
  agents that declare them, and results gain a `Diagnostics` field of up to
  256 KiB, redacted by the agent, kept 14 days. The agent refuses the
  repair while an update is in progress, for a copy that is linked, owned or
  writable by anyone but the system, administrators or root, or whose SHA-256
  is not the one EasyRMM recorded for the device's build, which the server sends only when it publishes that build; only then does it
  run the copy's `repair-install`. Migration 00043 and the engine's
  database gain a column for the diagnostics.

- **Reconnect remote access, with the reason a device's remote access is
  down, and two default alerts**
  ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md),
  slice R1). The EasyRMM agent reports MeshAgent's state with each
  heartbeat: installed, running, the MeshCentral host its settings name
  and the last error it read. The device page replaces "its MeshAgent is
  not connected" with the reason: not installed, installed but not
  running, settings for another server, its node in another site's
  MeshCentral group, or running but not connected since a time. **Reconnect
  remote access** (with `device.edit`) has the EasyRMM agent restart
  MeshAgent and, if MeshCentral still does not see it, put its program and
  settings back from the server's signed copies, keeping its node identity;
  the page shows each step and how it ended. Two shared alert policies,
  both on, open after 15 minutes: **Remote access down** (the agent checks
  in, MeshAgent is not connected) and **EasyRMM agent silent** (MeshAgent
  is connected, the agent does not check in). They open nothing for a
  device being removed, and judge nothing while EasyRMM cannot see
  MeshCentral or for 15 minutes after it can. Migration 00041.

- **Repair patching agent, automatic repairs and the recovery copy**
  ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md),
  slice R2). **Repair patching agent** (with `device.edit`) has the EasyRMM
  agent restart the EasyPatch agent and, if the engine still does not hear
  from it, reinstall its package of the same version over it
  (`msiexec /fa`, `apt-get install --reinstall`, `dnf reinstall`), keeping
  its enrollment; the install that enrolls an agent never runs. EasyRMM
  reads each EasyPatch agent's last check-in from the engine every 5
  minutes. Unless an organization turns **Repair agents automatically**
  off (`org.manage`, on by default), EasyRMM now starts repairs itself for
  MeshAgent not connected (10 minutes) and a silent EasyPatch agent (30
  minutes), at most once per target per device in 6 hours and 3 a day,
  judging nothing while MeshCentral or the engine cannot be reached or for
  15 minutes after; an attempt that ends broken raises a **Repair failed**
  warning with the last step's diagnostics. The agent keeps a copy of its
  own program in its protected state folder after an update has reached the
  server, and the new `easyrmm-agent repair-install` puts an enrolled agent
  back in place (program, service, start). Migration 00042.

### Fixed

- **Reconnect remote access on a MeshAgent that will not stop**
  ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md)).
  On Windows, a MeshAgent service that ignored its stop request failed the
  restart ("did not stop within 30 seconds") and the repair ("Access is
  denied" replacing `meshagent.exe`, which its session helpers still ran).
  After 30 seconds the agent now ends the service's process and every
  process that runs exactly `meshagent.exe` from EasyRMM's MeshAgent folder
  (never another vendor's MeshAgent), waits for them and confirms the
  service reports stopped. The repair retries a denied rename, then moves the
  old program aside and deletes it (at the next restart if it stays locked),
  clears leftovers of earlier attempts and confirms the service runs.

### Security

- **Read-Only users no longer see what scripts printed or the arguments
  they were given, and every read is recorded.** A run's output and a
  job's argument values can hold a recovery password, a token or a key.
  Until now everyone with `job.view`, Read-Only included, could read them
  on the run's and the job's pages, and nothing recorded who did
  ([ADR-0063](docs/architecture/adr/0063-who-sees-job-output-and-arguments.md)).
  Now:
  - a new permission, `job.view_sensitive`, held by Technicians and above
    where their role is, opens them. Read-Only still sees every job and
    run, its status, exit code, error and timings, the script as run and
    how many arguments it had; the console says *Hidden: needs permission
    to see job output* where the output would be;
  - output and argument values leave every job and run answer of the API,
    for everyone, and come only from `GET /api/v1/job-runs/{id}/output`
    and `GET /api/v1/jobs/{id}/arguments`. Each read is recorded in the
    audit log (*Viewed job output*, *Viewed job arguments*) in the same
    transaction, super administrators' included; a refused read is
    recorded as denied, at most once per user and run in 10 minutes and at
    most 20 times per user in 10 minutes. After 20, that user's further
    refusals are not recorded until the 10 minutes pass, so a gap in the
    denied records is not proof that nobody tried. The server's database
    role can no longer select them directly. Scripts
    that read `stdout`, `stderr` or `args` from the run and job answers
    move to the new endpoints; `/api/v1` has no written compatibility
    policy, and the console is its only client in this repository;
  - output is kept for `EASYRMM_JOB_OUTPUT_RETENTION`, 30 days by default
    (or `EASYRMM_JOB_RETENTION` when that is shorter), counted from when it
    arrived; the job and its runs stay for `EASYRMM_JOB_RETENTION`. **The
    first purge after the upgrade empties output that arrived more than 30
    days before.** Set `EASYRMM_JOB_OUTPUT_RETENTION=2160h` to keep 90 days
    as before;
  - **Remove output** on a run's page empties its output at once, for
    Technicians and above, recorded as *Removed job output*;
  - a refused hardening result no longer quotes a module name from the
    script's output in the run's error or the server's log.

  Reads before the upgrade left no record. Treat a secret that a job
  printed, or that was passed as an argument, within the job retention
  before the upgrade as seen by every Read-Only user of its site, and
  change it. For BitLocker, add a new recovery password, then remove the
  old one. A console tab left open across the upgrade can go blank on a
  job's page, and says "Nothing was written" on a run's page, until it is
  reloaded. From this release on, a console page that fails to render
  offers **Reload** instead of going blank.

  **The upgrade fills in the output sizes of every run that has output,**
  in one pass, while `job_runs` and `jobs` are locked: jobs and runs
  cannot be read or written until the migration ends. Measured on a test
  database: 3 seconds for 50,000 runs with 1 KB of output each, and under
  a second for 5,000 runs with 16 KB each. It needs free disk about the
  size of the runs with output as stored in the table, 69 MB for those
  50,000 runs; output large enough to be stored apart (TOAST) is not
  copied, 1 MB for the 5,000. `VACUUM`, which autovacuum runs, makes that
  space reusable.
- **Functions that run as the database owner no longer look in a
  session's temporary schema first.** EasyRMM's `SECURITY DEFINER`
  functions, which run as `easyrmm_owner`, did not name `pg_temp` in their
  `search_path`. PostgreSQL then searches a session's temporary objects
  before its own for tables and types, so a database session of the
  server's role, for example through a flaw in the server, could have had
  its own code run as the owner. This covered the audit log's functions
  (`easyrmm_audit_append`, `easyrmm_audit_verify`, `easyrmm_purge_audit`)
  as well as the new ones above. Now:
  - every such function names `pg_temp` last (migration 00029 for the
    older ones), and a test fails the build for one that does not;
  - the server's role and `PUBLIC` can no longer create temporary tables
    in EasyRMM's database. The server never used them.

  The revoke needs `easyrmm_owner` to own the database, as the Docker
  install and the documented external setup make it. Under another owner,
  or when the server's role keeps the right through another grant, the
  upgrade still pins the functions, leaves `TEMPORARY` in place, and logs
  a warning with the statements to run as a superuser
  ([database.md](docs/architecture/database.md)).
- **The Windows agent checks its state folder before reading it.** Any
  user may create folders under ProgramData, and the agent protected
  `%ProgramData%\EasyRMM\Agent` only when it saved an enrollment. A
  standard user could have prepared that folder before the agent was
  installed, or after it was removed, and had the install and the service,
  which runs as SYSTEM, use what they left there. Now, before any command
  reads or writes its state, and before the service opens its log, the
  agent checks:
  - that every folder from ProgramData down is a plain folder that the
    system or an administrator made;
  - that no one but the system, administrators and TrustedInstaller may
    change the state folder or what it holds;
  - that each file it reads or writes there is a plain file with a single
    link, owned by the system or an administrator, that no one else may
    change. This covers the enrollment, key, status, job journal, log,
    update marker and EasyPatch downloads.

  A folder that fails is moved aside, as `<name>.untrusted-<time>`, and made
  anew. A file that fails is moved aside, and the configuration and the key
  go together. A state folder whose access list differs from the agent's
  own, but lets no one else change anything, such as one with entries in
  another order, an extra entry for administrators, or one that lets users
  read, keeps its enrollment: the agent sets its own list back and logs a
  warning. The agent never reads what it moved aside: it carries on as
  not enrolled, and an install enrolls anew. The scripts' working folders,
  which the check leaves out, are emptied when the agent starts. On
  Windows, `easyrmm-agent status` now needs an administrator. Linux is
  unchanged: only root reaches its state folder there.
- **`setup.sh` writes nothing through a link Authentik's containers plant.**
  As root, it wrote the administrator's invitation in
  `authentik/invitations/`, which the `authentik-setup` container can write,
  by a name that container could have made a link: a compromised container
  could have had root overwrite any file on the host, and own it, at the next
  upgrade. `setup.sh` now writes Authentik's files where only root can and
  renames them into place, and keeps its record of the first invitation in
  `authentik/invitation-issued`, which no container can reach. The Authentik
  end-to-end test plants those links.
- **MeshAgent's binary and settings are signed.** The agent fetched them
  from the server over TLS only; since agents trust the system's
  certificate authorities, a TLS-terminating proxy or an inspecting
  firewall could have changed what then runs as SYSTEM or root. The server
  now signs both with the job key the agent pinned, over the device and
  the request's single-use nonce, and the agent installs neither unless
  the signature verifies (ADR-0015, amended).
- **The agent bounds the server's heartbeat interval** to between 10
  seconds and 10 minutes, so that an answer changed on the way cannot
  silence it.
- **Releases come only from `main`, in two forms.** The release workflow
  published any tag `easyrmm-vX.Y.Z-<anything>` on any commit. It now
  accepts only `easyrmm-vX.Y.Z` and `easyrmm-vX.Y.Z-rc.N` (no leading zeros),
  only on commits on `main`. `.github/rulesets/` holds the rulesets that
  protect `main` (pull requests with CI passed) and limit release tags to
  administrators, with how to apply them (ADR-0052).

### Added

- **Agent logs: read what the agents are doing from the device's page, in
  a new Logs tab** ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md),
  Part L; [guide](docs/operations/agent-logs.md)). The EasyRMM agent now
  has a log level, Info, or Debug while the device is in verbose mode. It
  keeps its records, and the new lines it reads from the EasyPatch agent's
  log and MeshAgent's, in a file of at most 20 MB in its state folder
  (oldest dropped first, the count of drops reported) and sends them in
  signed batches every 30 seconds, every 2 seconds while someone has the
  Logs tab open. Secrets are removed on the computer and again on the
  server (`ert_` and `ept_` tokens, bearer tokens, PEM blocks, and values
  of fields named like secrets). The server keeps records for 14 days
  (`EASYRMM_AGENT_LOG_RETENTION_DAYS`, 1 to 90), deletes them in batches,
  and stores at most 200,000 a device a day. The tab has a live tail,
  filters by source, level, time and text, *Verbose for…* (1 to 24 hours,
  2 by default, on a device or its group, audited, ends by itself) and a
  download as text or JSON lines (audited). New permission `log.view`,
  held by Technicians and above; verbose mode needs `device.edit`. The
  EasyPatch agent's own level is not changed by verbose mode yet, and the
  collection of logs through patching when the EasyRMM agent is down is
  the next slice. Migration 00040.
- **Move devices between groups, sites and organizations.** Drag a device
  (or the devices chosen in the Devices list) onto a group, site or
  organization in the tree, or use *Move to…* in a tree row's menu, the
  Devices list or a device's page; a move to another site or organization
  asks first and names what follows. `POST /api/v1/devices/move` moves up
  to 500 devices all or none, audited, with `device.edit`, plus
  `site.manage` on both sites for another site and `org.manage` on both
  organizations for another organization. Remote access follows: the
  MeshCentral node moves to the new site's device group and the agent
  rewrites MeshAgent's settings. Moved to another organization, a device's
  queued runs are canceled, a run in progress refuses the move, its remote
  sessions end and its alerts are removed; job runs, patch history and audit
  records stay with the old organization. A site's menu in the tree offers
  *New group*, a group's *Rename* and *Delete*. See
  [Moving devices](docs/operations/moving-devices.md) (ADR-0069).

- **One device tree on every view, with device groups.** The sidebar's tree
  now has four levels, organization, site, device group and device, and
  the same tree shows on Organizations, Devices, Alerts, Scripts, Jobs and
  Patching (ADR-0069).
  Choosing a node narrows whatever the view lists: a group or a device
  sets `groupId` or `deviceId` in the address, and the lists on every view
  follow. The tree loads a node's devices when it is opened (the fleet is
  no longer fetched whole), searches names on the server, and draws only
  the rows on screen. New in the API: `groupId` on `GET /devices`,
  `/alerts`, `/jobs`, `/job-runs`, `/scripts`, `/software` and
  `/software/devices`; `ungrouped=true` on `GET /devices`; `deviceId` on
  `GET /patching/devices`; `groupId` on each device's entry in
  `GET /alerts/devices`; and `GET /device-tree` for the groups and the
  device counts the tree shows before a node is opened. The patching
  engine counts updates, jobs and alerts for a whole site, so those tabs
  show the site of a chosen group or device and say so.

- **Hardening checks for Windows computers and servers, through the API**
  ([ADR-0054](docs/architecture/adr/0054-hardening-windows-computers-and-servers.md),
  W1; [guide](docs/operations/hardening.md#windows-computers-and-servers)).
  `POST /api/v1/jobs/hardening` takes `"platform": "windows"` and checks 23
  modules, from accounts and the firewall to BitLocker and LAPS, with
  Windows PowerShell 5.1 as LocalSystem. A check changes nothing it
  reports on. For each setting it reports the value, what EasyRMM wants,
  and who else owns it: Group Policy (read from Windows' own record of what
  it applied), registry preference items, an MDM, Defender for Endpoint, a
  Configuration Manager client, DSC, Azure machine configuration, OSConfig,
  Tamper Protection, or another antivirus or firewall (on servers, another
  vendor's filtering platform provider). A value a Group Policy object
  deletes is Group Policy's. Where EasyRMM cannot tell, the setting is
  *check only*, with the reason, a record that could not be read
  included. What the check could not read is never taken for an answer:
  such a setting is *unknown* with the error, a module none of whose
  settings could be read (or whose Defender or BitLocker state could not
  be) *failed*, and a role or join Windows did not report *unknown*, which
  makes the computer check only and what turns on whether it is a domain
  controller *unknown* too. On a computer enrolled in an MDM every value
  no other owner holds is *check only*, until the MDM reader is proven on
  an Intune-enrolled computer. The accounts module reports whether the
  computer is exposed: failed sign-ins from public addresses, or 10 or
  more for one account within 15 minutes. The platform says which
  Windows it is, its role, how it is joined, and whether apply will be
  supported there. Each module lists
  the NIST SP 800-53, SP 800-171 and ISO/IEC 27001 controls that DISA's and
  NIST's published mappings relate it to, with their sources. Every run
  first checks `%ProgramData%\EasyRMM\Hardening`, where apply will keep its
  record. It refuses a folder that someone other than SYSTEM or
  Administrators could write to, or that is reached through a link. The
  console's **Hardening** tab and its check dialog stay Linux's until W3;
  a checked Windows device's summary shows in **Devices**. Applying and
  undoing come with W2.
- **Downloading a job's output and results** (ADR-0064, slice 1). A run's
  page offers **Download** beside **Copy** on each stream, and
  **Download run** (the run as JSON, both streams with it); a job's page
  offers **Download output (ZIP)**, a folder for each finished run the
  user may read and `runs.csv` saying for every run whether its output is
  in, and **Download results (CSV)**, every run's status, exit code, error
  and times without output. Each is shown only where it can work. Output
  downloads go through ADR-0063's reads: `job.view_sensitive` at the run's
  site, and each recorded as *Downloaded job output* with what was
  downloaded, in the same transaction. The archive records every run it
  holds and commits those records before the first byte is sent; if they
  cannot be written nothing is sent, and output removed in between is
  listed as removed. Each person may download six archives at once, then
  one every 10 seconds (up to 11 in the first minute, six a minute after,
  counted by each server process); another is answered 429 with
  `Retry-After`. The results need only
  `job.view`, are recorded as
  *Downloaded job results* (`job.results_export`), and neutralize formula
  cells as reports do. API: `GET /api/v1/job-runs/{id}/output?download=stdout|stderr|json`,
  `GET /api/v1/jobs/{id}/output.zip` and `GET /api/v1/jobs/{id}/runs.csv`
  ([guide](docs/operations/scripts-and-jobs.md#downloading-output-and-results)).
- **PowerShell 7 scripts** (ADR-0064, slice 1). A script's shell can be
  **PowerShell 7** (`pwsh`); `powershell` scripts still run in Windows
  PowerShell 5.1, unchanged, and the console now names that shell
  *Windows PowerShell 5.1*. Run as LocalSystem, the agent uses only a
  PowerShell 7 no standard user can change: it looks in Program Files and
  Program Files (x86) only, never the `PATH` or a user's folders, takes the
  newest stable 7 or later built for the processor, and before each run
  checks that the install, the folders above it, the module folders and
  configuration files the run reads can be changed only by Administrators,
  SYSTEM and TrustedInstaller and hold no links or junctions (except the
  hard links Windows keeps in Windows PowerShell's own module folders). A
  module an installer left open to users fails the run, naming it. Previews,
  32-bit builds, PowerShell 6 and Microsoft Store installs (winget's
  default since PowerShell 7.6) are listed and never run. Runs get the
  system's module folders only, and PowerShell 7's telemetry and update
  check off. Where no usable PowerShell 7 is found the run fails without
  running the script, unless its author set **Where PowerShell 7 is
  missing** to Windows PowerShell 5.1 (`pwshFallback`, copied into each
  job). The check also refuses a folder above the install or a module
  folder that someone else could replace, a module folder the
  configuration names that does not exist, and a file open in another
  program that may write it; files Windows compressed or deduplicated are
  plain files. A run holds `pwsh.exe` and the install's libraries open,
  unwritable, until its process is created. After fixing an install's
  permissions, restart the computer. An install whose module folders or
  configuration fail, with a file open in another program or with more
  than one hard link, whose version is not a version, or that could
  not be read or checked (a `Program Files\PowerShell` that cannot be
  listed included, shown as *could not be checked*, not as PowerShell 7
  missing) is *found, not usable*: runs use another install that passes
  every check, or fail, naming the blocked install the Hardware tab lists
  first, without falling back to Windows PowerShell 5.1,
  which loads from the same module folders and to which anyone who may
  read a file could otherwise send scripts. A script that falls back runs
  Windows PowerShell with a module path of checked folders only, never the
  computer's, written so that Windows PowerShell adds no folder of its own
  (with Windows' default `PSModulePath`, CI's runners showed it adding a
  relative one); a `PSModulePath` in the registry that names a variable
  the agent cannot expand as Windows PowerShell would stops PowerShell 7
  runs and the fallback. Migration 00033 adds the shell and the new
  columns, its checks unvalidated; migration 00034 validates them and
  fills each device's PowerShell 7 flag and blocked reason from its stored
  inventory
  ([guide](docs/operations/scripts-and-jobs.md#powershell-7)).
- **Every run records the program it used**: edition, version,
  architecture and path, read from the file just before it starts, and
  whether a PowerShell 7 script fell back to 5.1. Shown on the run's page
  ("PowerShell 7.6.10, 64-bit"), as the **Program** column of a job's runs,
  and in the results CSV and downloads, to everyone with `job.view`. Runs
  from agents of earlier releases say *Not reported by this agent's
  version*.
- **A Windows device's PowerShell installs**: the inventory lists Windows
  PowerShell and each PowerShell 7 found, and the **Hardware** tab shows
  which one PowerShell 7 scripts run in and why each other is not used,
  or *Found, not usable* with the reason. The run dialog warns how many
  chosen devices reported no usable PowerShell 7 and what the script does
  there.
- **Agents say which jobs they take.** The agent's poll lists the job
  capabilities its build takes (`accepts`; `job.pwsh` from Windows agents),
  kept on the device for that build. A PowerShell 7 job is sent only to an
  agent that listed it; starting one on a device whose agent cannot, or has
  not said, is refused with the reason, the device picker leaves such
  devices out, and a run left waiting says why and expires with that
  reason, as does a run the agent took before changing versions. The agent
  sends the list, its PowerShell installs and a run's program only to a
  server of protocol level 2 or higher (ADR-0009); a result waits at most
  until 30 seconds after the agent started to learn the level.
  **Agents of 1.0.0-rc.4 and earlier never list it: update them to run
  PowerShell 7 scripts.** Every other job runs on them as before: the
  integration tests run the rc.4 agent, built from its tag, on Linux
  through Bash, sh and Python scripts with arguments and exit codes, a
  timeout and a cancel.

- **The customer record** (ADR-0066, slice 1, the first of its three pull
  requests). An organization's **Overview** shows its main phone, email,
  website, business hours with *Open now* or *Closed now*, and
  after-hours instructions, its primary and emergency contacts, and each
  site with its address and whether it is open now; a **Contacts** tab
  lists the people to call at the customer, the organization's own and
  each site's, with one primary for the organization and one per site,
  secondary, and an emergency flag.
  A site's page shows its address as fields (two lines, city, region,
  postal code, country) beside the free text, its own hours or the
  organization's in the site's time zone, its contacts, and **Places**:
  buildings, floors, rooms, racks and others, up to four deep. Two new
  permissions: `doc.view`, held by every built-in role, and `doc.manage`,
  held by Technicians and above, at the organization or site where the
  role is; site-scoped people see their sites' contacts and places, not
  the organization's own contacts, which row-level security enforces in
  PostgreSQL. Every change is audited without the text typed in: the
  records name the fields that changed, and keep a contact's priority and
  emergency flag and a place's kind and the ID of the place it is inside
  (`parentId`), never a contact's name, job title, email address, phone
  numbers or note, or a place's name. A new primary contact and the one it
  replaces each get a record, naming the other by ID. Email addresses are
  plain ones only: characters such as `?` and `&`, which would add headers
  to a `mailto:` link, are refused; letters beyond ASCII, as in
  `zoë@example.com`, are taken, the server and not the browser judging
  them. A **Contacts** report exports them as CSV.
  Contacts are personal data of the customer's staff:
  [PRIVACY.md](PRIVACY.md) says what is kept and why. See
  [The customer record](docs/operations/customer-record.md).

- **Patch all, Schedule restart all and Update all now** (ADR-0030,
  amended 2026-11-22). With an organization chosen, and a new **site**
  filter beside it, the Patching overview offers **Patch all…** and
  **Schedule restart all…**; with a site, also **Update all now…**, which
  installs every available update now and restarts devices if the updates
  need it, Windows devices first (Linux when ticked). The organization's
  page has Patch all, a site's Update all now. The server reads "every
  device" when the request runs: those with a linked EasyPatch agent, not
  stopped, that you may patch; the dialog says how many, by platform, and
  how many are left out and why. Installs go to the engine 200 devices at
  a time with no limit on the organization's size, and each batch is
  reported, even if the page is closed meanwhile; every available update
  reaches at most 1,000 devices, splits a device's updates into jobs of at
  most 500 (the engine's limit), and leaves out updates excluded on a
  device, held, application updates the policy does not approve, feature
  upgrades unless ticked, and updates in the rollout delay if unticked. One audit
  record per request (`patch.install_all`, `patch.restart_all`) names the
  organization or site, the counts, what was left out, the batches and the
  presets. New: `GET /api/v1/patching/scope`,
  `POST /api/v1/patching/install/plan`, and `all`, `organizationId`,
  `siteId`, `platforms`, `updates`, `features`, `restart` and
  `confirmServers` on installs and restarts. See
  [Patch all](docs/operations/patching.md#patch-all-schedule-restart-all-update-all-now).
- **Restart after the install.** The install dialog, wherever it opens,
  offers *Don't restart* (the default), *Restart if the updates need it*
  and *Restart when done* (at most 100 devices), with the restart's modes;
  servers restart only when ticked by name. The patching engine cannot
  restart when an install ends, so EasyRMM does: it keeps the choice in its
  database (migration 00038), watches each install every minute, and asks
  the engine for one restart once the install has completed, never after
  one that failed, was cancelled or expired; it waits for an install the
  engine timed out; an install that waits for a restart gets one then, up
  to three, and the last when it ends; a restart already scheduled for
  later is left as it is. A restart of EasyRMM's
  server neither loses nor repeats it. The install's job shows the choice
  and what became of it. See
  [Restart after the install](docs/operations/patching.md#restart-after-the-install).
- **A patch job in full** (ADR-0030, amended 2026-11-22). Opening a job
  under **Patching → Jobs**, or from a device, now shows a summary (status,
  result, how long it took, whether the device needs a restart to finish,
  the engine's error with what its code means), how it started (who, as
  what, as part of which Patch all and with which updates, from EasyRMM's
  audit log; a retry links the job it runs again), the device (linked, its
  organization and site, its operating system and build and whether it
  still gets security updates, both agents' versions, online and last
  check-in, a pending restart), each update (KB or package and the version
  it replaces, classification, severity, size, release date, CVEs, whether
  CISA lists it as exploited and by when it must be fixed, its advisories,
  its error, its state on the device now) with totals, and a timeline of
  the job's times and the engine's events. A Windows Update error code is
  shown in hex with what it means and what to try, or as an unknown code.
  Long lists show their first entries and the rest on request. The engine
  keeps no output of patch jobs, so there is no log to show. The job's
  answer in the API gains `device` and `origin`; what the engine knows of
  its updates is read once, apart, from
  `GET /api/v1/patching/jobs/{id}/facts` (`updateFacts`,
  `updateFactsError`). See [Jobs](docs/operations/patching.md#jobs).
- **Disk health** (ADR-0065, slice 1). The EasyRMM agent reads each disk's
  own health record every 30 minutes, NVMe's health log and ATA's SMART
  with a fixed list of read-only commands, on Windows and Linux, and sends
  it in a report of its own (`POST /api/agent/v1/hardware`, one in 10
  minutes per device with bursts of 6). The server judges every reading
  with one set of rules: *Healthy*, *Warning*, *Failing*, *Unknown*,
  *Unavailable* or *Unsupported*, each with a reason; a disk is never
  shown healthy because something could not be read. A device's
  **Hardware** tab shows each disk's health and firmware, and a disk's
  panel its facts, ATA attributes, last 30 days and open alerts;
  **Devices** gains a *Disk health* column and filter. Disks behind a
  hardware RAID controller, SAS and USB disks show *Unavailable* until
  later slices read them. See [Disk health](docs/operations/disk-health.md).
  - **Disk health alerts**, one per disk: a `disk_health` policy watches
    one check, *failing*, *errors*, *pending*, *wear* or *temperature*,
    and resolves after two readings in a row clear it. Five shared
    policies come with it, only **Disk failing** turned on. A disk that
    disappears keeps its alerts; they resolve on their own (*Disk gone*,
    `subject_gone`) once it has been missing from the device's disk
    readings for 14 days. See [Disk health policies](docs/operations/alerts.md#disk-health-policies).
  - **History**: every reading for `EASYRMM_METRICS_RETENTION`, then one
    row per disk and day for `EASYRMM_HARDWARE_RETENTION` (new; `17520h`,
    730 days, by default, at least the metrics retention). About 0.3 MiB
    per disk in the database and its backups.
  - **Each disk's firmware revision** is in the inventory, and on Linux a
    SATA disk's whole model (40 characters, where the kernel's listing
    holds the first 16). Every device uploads its inventory once after
    its agent is updated.
- **`setup.sh --upgrade`** prepares an upgrade with the deployment's own
  settings, all read from `.env`: the options it was installed with are not
  given again and nothing is asked. It sets the release's server version
  from a bundle, lists settings the release adds, makes the data
  directories under `.env`'s data root (rerunning `setup.sh` without
  `--data-root` used the default one), and issues no Authentik invitation.
  The upgrade guide now uses it (ADR-0052).
- **The server can be held by the updater** (ADR-0052's server side).
  `setup.sh` makes `${EASYRMM_DATA_ROOT}/updater/status`, root's with mode 755, which the
  server and the engine's worker mount read-only at
  `/run/easyrmm-updater`. While a file
  named `hold` exists there, the server answers its health check and
  nothing else: the console, the API, agents, the engine's agents and
  Authentik's and MeshCentral's names get `503` with `Retry-After`; ACME's
  challenges are still answered. The server reads it before it opens its
  listeners and looks again every second; its health check passes while
  held and says so.
- **Restarts and upgrades raise no offline alerts.** Offline policies
  count every device as seen no earlier than 5 minutes after the server
  began serving agents (its start, or the end of a hold), the longest
  agents wait between attempts. The rule only delays openings: an offline
  alert already open stays open, and resolves only when its device checks
  in.
- **Edge builds.** Every build of `main` that passes CI is published as a
  version: `v1.0.0-rc.4.edge.412.1` after a release candidate,
  `v1.0.1-edge.415.1` after a release. The server image the tests ran is
  pushed unchanged as `easyrmm-server:<version>`, and the bundle, its
  manifest and the manifest's Sigstore bundle as the OCI artifact
  `ghcr.io/paulmataruso/easyrmm-deploy:<version>`; `edge` moves to the
  newest once it verifies. An edge build runs the last release's patching
  engine, so CI also runs the contract and bundle tests against it. Edge
  builds older than 30 days are deleted (ADR-0052;
  `docs/architecture/edge-manifest.md`).
- **The release manifest names everything a deployment runs**: schema
  version 2 adds the bundle's SHA-256, every image by digest, PostgreSQL's
  major version and Authentik. A release also publishes the Sigstore
  bundle of its attestation beside the manifest, so that verifying needs
  no GitHub API.
- **Applying and undoing hardening on Linux computers** (ADR-0051, its
  second part). A Site Administrator or above (the new `device.harden`
  permission) can apply each of the 14 areas through the API
  (`POST /api/v1/jobs/hardening`, modes `apply` and `undo`); Technicians
  keep checking. Apply changes only what the check found missing, and only
  to make it stricter, then checks again: a second apply changes nothing.
  Before changing anything, each area records on the computer (in
  `/var/lib/easyrmm-hardening/`) the files, modes, kernel values,
  services, packages and rules it changes; undo puts back what is still as
  apply left it, says what it left and why, and removes the record. Undo
  removes auditd, where apply installed it, only when no other rules file
  needs it; `/var/lib/easyrmm/auditd-installed` remembers that EasyRMM
  installed it, for log collection to share. An area that fails part way
  is put back as it was, but for packages it installed that cannot be
  removed, which it names; a job that is killed leaves the area half
  applied, which a later apply finishes and undo reverses. A package step
  cut short no longer fails every later one: before each, apply and undo
  finish an interrupted dpkg (`dpkg --configure -a`) or, on RHEL 8, an rpm
  database a killed rpm left needing recovery, once no other package
  manager is using it; the area's result and the audit log record it, and
  an area whose recovery fails, or that waited five minutes for another
  package manager, fails and says why, naming the packages the recovery
  finished. Apply and undo run for up to an hour (a check, 30 minutes),
  and the script works to that limit: it stops a step that would run past
  it, fails an area whose package step lacks the time it needs, and does
  not run the areas after it (*Not run*). Canceling a run stops the step it
  is in, and records the packages an installation it stopped had added, so
  that undo removes them. Undo removes only packages still at the version
  apply installed, and never purges them: their configuration files, logs
  (the audit trail among them) and data stay, and on Debian and Ubuntu the
  result names the packages `apt-get purge` would clear. It gives a
  directory an installation changed its mode and owner back, and removes
  the files the installation made that its packages leave, once those
  packages are gone, removes
  generated files only as they were made, keeps symbolic links and SELinux
  labels, and refuses the firewall alone while fail2ban bans with it; an
  installation never removes a package; fail2ban's bans stop growing at a
  day; USB storage is refused where `/etc/fstab` needs a USB disk to boot.
  Password sign-in goes off only where root or an administrator who may
  sign in has a key that parses as one, and root's password sign-ins are
  read from what sshd itself wrote to the journal.
  Apply and undo run on the releases CI's machine tests cover (Debian 12
  and 13, Ubuntu 22.04, 24.04 and 26.04, Rocky Linux 8, 9 and 10, AlmaLinux
  9 and 10, Fedora 45); other supported releases are checked only. Undo also runs
  on the computer without the agent:
  `sh /var/lib/easyrmm-hardening/easyrmm-hardening.sh undo all`. Each
  device's latest result now carries, per area, what apply or undo did and
  whether a record is kept. The console's job page names the mode, and the
  device's **Hardening** tab shows the state each leaves; starting them
  from the console comes next. See
  [Hardening Linux computers](docs/operations/hardening.md).
- **The host updater, `easyrmm-updater`** (ADR-0052, feature 4a). Run as
  root, `setup.sh` installs it with a systemd service and a timer (hourly,
  and five minutes after the host starts),
  configured in `/etc/easyrmm/updater.conf` (`--no-updater` installs
  none; `--auto-upgrade` turns automatic upgrades on, which are off
  otherwise). `easyrmm-updater upgrade [version]` verifies the release or
  edge build against its Sigstore attestation for this repository's
  workflow, checks the bundle and every image against its manifest, pulls
  while the server runs, stops it, backs up the data root (PostgreSQL's
  whole cluster with it, so Authentik's database too where it is
  installed) and the deployment, checking each copy against its source,
  sets the new bundle up with its `setup.sh --upgrade`,
  starts it held and confirms it; when the new version does not start, it
  restores the backup and records the rollback in the audit log.
  `easyrmm-updater rollback` undoes a confirmed upgrade within 24 hours,
  after saying what it loses; `status` and `check` change nothing. A
  version whose manifest names a required upgrade stop (`upgradeFrom`)
  above the lowest of the running server's version, `.env`'s, the
  updater's record and the updater's own is refused before anything
  stops, naming the version to install first; automatic upgrades install
  that stop first, and never go below the highest of the first three. An
  attempt cut short (killed, or the host restarted) is finished by the
  next run from what it recorded, which is on the disk before each step
  begins. A command of its killed by a signal brings the previous version
  back at once without counting against the version, and the updater's
  own process ending during the stop or the backup is finished so by the
  next run; after two attempts at one version cut short so, automatic
  upgrades wait for an operator, and `status` says why, so that no version
  takes the server down every night. A step it cannot record from step 5 on, a command
  killed once a stop was asked for, or bringing the previous version back
  cut short, stops it where it is, the server held, for the next run.
  systemd's stop (`KillMode=mixed`) and Ctrl-C reach the updater alone,
  which runs on to the attempt's end for up to 30 minutes. After a
  rollback that failed the updater does nothing until it is run with
  `--deployment-repaired`. It refuses, before anything stops, a data root
  holding links at its top, links anywhere that lead out of it (a mount's
  way included) or mount points, a host without room on each disk for
  everything that goes on it, a `.env` it could read otherwise than
  Compose does or that sets a Compose setting but `COMPOSE_PROFILES`,
  another Compose file beside `docker-compose.yml`, and a volume a backup
  would not hold. `.env` is read by Compose's rules, by the updater and
  `setup.sh` alike, so a quoted value, such as a sender with a name
  (`EASYRMM_SMTP_FROM="EasyRMM <rmm@example.com>"`), is read as Compose
  reads it. A version that ran out of room once the deployment stopped
  waits for an operator, and `status` says how many bytes it was short.
  Run as root, `setup.sh` holds the updater's lock for its whole run, and
  changes nothing while an attempt runs. The updater unpacks bundles into
  `/opt/easyrmm`, root's, through links only root can change, and removes
  only those. Each
  bundle carries it; a clone builds it with `make updater`. Guide:
  [the host updater](docs/operations/updater.md). The console's requests
  (feature 4b) come later.
- **Hardening checks for Linux computers** (ADR-0051, its first part). A
  technician can have the agent on a Linux device check 14 areas: SSH,
  the firewall, fail2ban, kernel settings, audit rules, file permissions,
  legacy services, kernel modules, sudo, time synchronisation, shared
  memory, USB storage, SELinux or AppArmor, and file integrity. It runs
  through the API (`POST /api/v1/jobs/hardening`, mode `check`). The check
  changes nothing on the computer. It reports, per area, whether the
  hardening is in place, partly, not at all, not applicable, managed by
  something else, or half applied, and what applying it would change.
  Each device's latest findings are kept (`GET
  /api/v1/devices/{id}/hardening`); the console lists hardening jobs and
  shows what each checked. Applying and undoing come next. The job table
  now takes job bodies up to 512 KiB, for the script; library scripts keep
  their 64 KiB limit.
- **A device's Hardening tab, and hardening across the fleet** (ADR-0051,
  H3). Linux devices with the agent have a **Hardening** tab: each
  module's latest state, what is missing, what applying it would change,
  and for the firewall the ports it would leave open; when the last check
  ran, by which job, on which distribution and release, and how far
  EasyRMM's hardening supports it, with *check only* explained. **Run
  check…** chooses the modules, the recommended ones preselected and the
  others with their risk beside them, and needs `script.run`; the
  findings need only `device.view`. **Devices** gains a **Hardening**
  column (*9 of 10 in place*) and a filter (needs attention, in place, not
  checked), also on the API (`GET /api/v1/devices?hardening=`), and devices
  in the API carry a summary of their hardening. Job runs can be listed by
  kind (`GET /api/v1/job-runs?kind=hardening`). The audit log names
  hardening jobs *Hardening job*. See
  [Hardening Linux computers](docs/operations/hardening.md).
- **The mail server in the console** (ADR-0053, slice 1). Super
  administrators set it under **Settings → Notifications → Mail server**:
  host, port, STARTTLS, TLS or none (only to a relay on the same machine),
  signing in with a password or not at all, and the sender's address and
  name. The password is sealed with `EASYRMM_SECRET_KEY`, write-only, and
  kept while the host, port, security and user name stay the same. It
  applies at once, without a restart: to invitations, password resets,
  whether password reset is offered, and the patching engine, which
  EasyRMM now gives the mail server on every change rather than once per
  start. `EASYRMM_SMTP_*` in `.env` still works and wins: the console then
  shows it read-only, and a mail server saved in the console before can
  still be removed. **Send test message** tries the form's settings, saved
  or not, one every 30 seconds, and shows the mail server's answer without
  repeating what a server that is not a mail server said. **Limits**, 30
  messages a minute and 9,000 a day by default, hold across servers:
  invitations and password resets go first, the last 10% of the day is
  kept for resets people ask for, and other mail stops at 80%. Every
  change and test is audited (`mail_server.*`), from and to. See
  [Mail](docs/operations/mail.md).
- **Signing in to Microsoft 365 with an application** (ADR-0053, slice 2),
  ahead of Microsoft turning password sign-in to Exchange Online's SMTP
  off by default at the end of December 2026. The mail server signs in
  with an Entra application's token (`AUTH XOAUTH2`, only over STARTTLS or
  TLS) to the sender's mailbox, from the application's tenant ID, client
  ID and client secret, or its certificate and RSA private key. Set it in
  the console (Settings → Notifications → Mail server, which fills in
  `smtp.office365.com`), in `.env` (`EASYRMM_SMTP_AUTH=microsoft365`, the
  IDs, and the secret or key only in files named by
  `EASYRMM_SMTP_CLIENT_*_FILE`), or with `setup.sh --smtp-tenant-id` and
  the other `--smtp-*` options, which copy the secret or key into
  `${EASYRMM_DATA_ROOT}/secrets` (`root:65532`, 0750 and 0440) and may be
  given alone on an existing `.env`. The secret and the key are sealed and
  never returned; tokens are kept in memory until 5 minutes before they
  expire and never logged. Microsoft's and Exchange's refusals are
  explained: SMTP AUTH off for the tenant or the mailbox, security
  defaults, a missing permission or service principal, a wrong secret, and
  sending over the rate: a password reset someone asked for is tried again
  a minute later, and an invitation or password link comes back to the
  administrator at once (the replies' texts come from Microsoft's
  documentation, not yet checked against a real tenant). The certificate
  must be PEM certificates alone, and only they are stored. `setup.sh`
  leaves the settings it keeps as `.env` has them, writes `.env` whole and
  renames it into place, and refuses a data root others can change, a
  linked `secrets` directory, hard-linked files in it, and a `$` in a mail
  setting (Compose reads it as a variable). **While an
  application signs in, the patching engine is given no mail server, so
  patching sends no email or monthly reports** until a later release; the
  mail server page, Settings → Patching (Notifications and Reports),
  Reports → Monthly patch reports, a report's failed email and the log say
  so. For patching's email meanwhile, use a relay or a password. See
  [Mail](docs/operations/mail.md#microsoft-365).
- **`easyrmm-server mail check`** connects to the mail server in force
  and signs in, getting a token first with an application, and quits
  without sending; it prints the answer and exits 1 on failure. The server
  runs the same check at start, after every change and daily, logs it, and
  the mail server page shows the last one, with the application's
  certificate and its end date, warned of from 30 days before.
- **Active alerts pulse in red in the console.** On a device's page,
  every active alert in the **Alerts** card pulses slowly in red (a
  resolved one never does), and the card's title shows how many are
  active. On the **Alerts** page and in the menu's **Alerts** tree, the
  name of a device with an active critical alert pulses too, with the
  critical icon beside it. One cycle takes 1.8 seconds, only text colour
  and a soft tint change, every state keeps 4.5:1 contrast in both themes,
  and with reduce motion turned on the red holds still. **Stop flashing**,
  on the Alerts page and a device's Alerts card, holds it still in this
  browser too. A disk's panel on the Hardware tab pulses and counts its
  open alerts the same way. Severity badges, icons and counts keep saying
  the same in words. See
  [What pulses in red](docs/operations/alerts.md#what-pulses-in-red).
- **A detailed card for every alert.** Select an alert's name wherever
  alerts are listed (the **Alerts** page, a device's **Alerts** card, the
  dashboard and a disk's panel) for everything recorded about it: its
  device, site and organization; the condition, policy and values that
  opened it; a chart of the measurement around it with the threshold and
  the time it was open; for disk health, the disk's facts; its times and
  acknowledgement; what it means and what to do next; the policy's other
  alerts on the device; and the raw JSON to copy. The card has its own
  address; **Close**, Escape and **Back** close it. An alert older than
  the measurements kept charts what is kept, and says so. Patching alerts
  get a card too: select a title under **Patching → Alerts** for its
  device or organization, times, what it means, what to do next and its
  JSON ([Patching alerts](docs/operations/patching.md#alerts)). The API adds
  `GET /api/v1/alerts/{id}/metrics`, and `policyId` and `subject` filters
  on `GET /api/v1/alerts`. See
  [An alert's card](docs/operations/alerts.md#an-alerts-card).

### Changed

- **Patching uses the sidebar tree.** Its organization and site pickers are
  replaced by the same organization and site tree as Devices, which narrows
  every Patching tab and keeps the tab and filters.
- **A site's address moves to its details.** The free-text address is
  edited under **Address and hours** on the site's page, with
  `doc.manage`, instead of in the site's **Edit**: `PUT /api/v1/sites/{id}`
  and `POST /api/v1/organizations/{id}/sites` no longer take `address`
  (they answer `422` with the field named) and
  `PUT /api/v1/sites/{id}/details` does. Existing addresses are kept as
  they are; nothing is read from them into the new fields. Without
  `doc.view`, a site's and an organization's answers carry empty
  details.
- **Deleting a site or an organization that holds contacts or places**
  needs them confirmed: the first try answers `409 documentation_exists`
  with their counts, and the console then offers **Delete site and its
  documentation** on a site's page, or **Delete organization and
  contacts** on an organization's. Through the API, send the counts back as
  query parameters (`?contacts=2&places=1`). Sites and organizations
  without any are deleted as before. The deletion's audit record keeps the
  counts; the contacts and places deleted with it get no records of their
  own.
- **Time zones must be names from the time zone database, as it writes
  them.** An organization's or site's time zone is one of the IANA names
  in the copy of the database the server is built with, such as
  `Europe/London` or `US/Eastern`, every one the console offers among
  them. Other spellings the system opens as the same zone, such as
  `Europe//London` or `./Europe/London`, were accepted and are now refused
  with the field named; upgrading rewrites any stored one as the name it
  stood for. Names held only by the server image's own zone files, such
  as `right/Europe/London` or `posixrules`, are left as stored and must be
  changed the next time that organization or site is edited: the console
  shows the error under the time zone field.
- **A downloaded report's audit record no longer quotes a search that can
  name a person.** For **Device inventory**, whose names are often their
  users', the two patch reports and **Contacts**, the record says
  `"searched": true` instead of the search text (`q`); **Installed
  software** still records it.
- **Upgrading adds five shared alert policies** for disk health, only
  **Disk failing** turned on. **Where a shared policy already has one of
  their names** (case aside), the new one is added as *… (disk health)*,
  for example *Disk failing (disk health)*; where both names are taken, no
  policy for that check is added. Check the **Policies** tab after the
  upgrade if you named policies that way.
- **An alert can be about one part of a device.** Alerts gain `checkName`,
  `subject`, `subjectLabel` and `detail` in the API, and a device can have
  one active alert per policy and disk. Changing a policy's check resolves
  its alerts as a changed condition (`policy_changed`), as changing its
  kind, threshold or minutes does.
- **Invitations and password reset emails come in HTML and text**, from a
  new mailer that sends each recipient a message of their own, can carry
  attachments, checks the mail server's certificate against the system's
  authorities with TLS 1.2 or later, and dials through the same address
  checks as EasyRMM's other outbound connections. When an invitation's or
  password link's email does not go, the console now says why: no mail
  server, or the mail server did not take it.
- **Invitations and password emails are limited**, so that no one
  administrator, organization or attacker can use up the mail server's
  day: per administrator an hour, per organization a day, per account
  (3 at once, then one every 20 minutes, resets and administrators' links
  together), and password resets people ask for per organization and on
  the whole platform, by the hour only, so that no one can keep them
  refused for a day. Each limit is the smaller of a fixed number and a share of
  the day's limit, and all are counted in the database, across servers
  (see the [Mail](docs/operations/mail.md#limits-on-invitations-and-password-emails)
  guide for the numbers). Past the administrator's own limit, an
  invitation or link is refused with `429` and a message that says when
  to try again, and the refusal is audited; past the account's or the
  organization's, it comes back to the administrator unsent, with the
  reason. A super administrator's invitations and links count only
  against their own limit. Without a mail server, links come back as
  before, unlimited.
- **Every `429` carries `Retry-After`.**
- **The patching engine's mail server comes from EasyRMM alone**: a mail
  server set in the engine itself is overwritten within a minute, and
  when EasyRMM cannot give the engine its own three passes in a row, the
  engine's is removed and Patching → Notifications says why. With several
  servers, one at a time gives it; another whose mail server differs logs
  an error and says so, rather than giving the engine its own in turn.
  A server that stops gives the work up at once, and another takes over
  at its next pass; a server whose connection to PostgreSQL died without
  a word is noticed in about 30 seconds, and another takes over; a
  pooler in transaction mode (PgBouncer's) is not supported. Servers compare theirs with a
  keyed HMAC of the one given, from which the password cannot be
  guessed, and change the engine's mail settings one at a time. The
  webhook switch no longer fails when EasyRMM's mail server cannot be
  read, leaves the engine's as it is then, and an engine that hangs no
  longer holds it up.
- **`.env`'s SMTP password and sender's name are checked** against the
  lengths the patching engine takes. Longer, EasyRMM still starts and
  sends, logs an error and shows it on the Mail server page.
- **A key rotation no longer makes servers say their mail server differs
  from the patching engine's.** The record of the mail server given to the
  engine is kept under each secret key, and servers compare under a key
  they have in common. A server that waits for another's change of the
  engine's mail settings tries again at its next pass, counting no failure
  and never removing the engine's mail server for it. One account's
  password emails are now limited exactly as the guide says, however old
  its earlier emails: before, emails over a day old were left out, which let
  an account get about two more a day.
- **`docker-compose.yml` mounts `${EASYRMM_DATA_ROOT}/secrets`** read-only
  in the server, and `setup.sh` (`--upgrade` included) creates it,
  `root:65532` with mode 0750. Back it up with `.env`
  ([Backup and restore](docs/operations/backup-restore.md)).
- **Password reset checks the address's limit before anything else**, and
  whether reset is offered is kept for five seconds, so requests anyone
  may send seldom reach the database. A reset takes its room under the
  limits before its link is made and never holds one database connection
  while it waits for another, so that many resets at once for one address
  cannot use up the server's connections; a reset refused under a limit
  makes no new link, so the last one sent still works.

- **CI and releases build the server image once.** Both platforms, amd64
  and arm64, are scanned and their agents checked against a release's
  build, byte for byte; the amd64 image runs the tests; and the build is
  pushed unchanged. CI no longer rebuilds and pushes it on every push to
  `main` before the other checks finish, and a release no longer pushes a
  build other than the one it scanned.
- **The server image's agents are cross-compiled on the build machine**,
  so the arm64 image hands out the same files as the amd64 one and as a
  release: an operator-signed release agent matches either (ADR-0049).
- **Releases check their files before attesting**: the bundle against its
  manifest, and the attached agents against the pushed image.
- **A release published out of order leaves `latest` where it is.**
  `easyrmm-v1.1.5` after `easyrmm-v1.2.0` tags the server image `1.1.5`
  and `1.1`, not `latest`, and is not GitHub's Latest release. A version's
  server image is pushed once; a release run again pushes nothing more.

### Fixed

- **A Windows computer whose name is longer than 15 characters links to
  its EasyPatch agent.** EasyPatch's agent can report Windows' NetBIOS
  name, the first 15 characters of the host name, so EasyRMM refused the
  link with "Host names differ". A name that is the other's first 15
  characters, ignoring case, now counts as the same.

- **No stray scrollbar under a page's tabs.** Every tab strip (the Alerts
  page's, a device's, Settings' and others) scrolled by a pixel, showing a
  tiny scrollbar under the tabs. The end-to-end tests now fail on any box
  that scrolls by a few pixels on the pages they visit.

- **Remote sessions work from every address the server answers on.**
  MeshCentral accepted a session's control connection only from a page on
  its own name, so it closed every session started from a console reached
  at another address (`invalidorigin`): the IP addresses of a DNS install,
  and an IP-only install's addresses other than its public one, such as a
  private address behind NAT. EasyRMM now writes the host of every
  MeshCentral origin it serves into MeshCentral's `allowedOrigin`; when
  they change, the next start rewrites the list and MeshCentral restarts
  with it (ADR-0016, amended).
- **Changing `EASYRMM_PUBLIC_URL` moves the bundled Authentik with it.**
  After the URL was changed in `.env` and `docker compose up -d` run,
  Authentik's worker did not apply EasyRMM's blueprint again, since it does
  so only when the file changes, and the URL comes from `.env`. The
  provider kept the old redirect URI, so signing in at the new URL failed
  at Authentik, and an invitation's sign-up and the application's link
  still went to the old one. At every start, `authentik-setup` now compares
  what the blueprint takes from `.env` (the URL and the client secret) with
  what Authentik holds, applies the blueprint again when they differ, and
  stops with an error unless they then match. When nothing changed, nothing
  is applied. The Authentik end-to-end test changes the URL and signs in at
  the new one.
- **Backups keep Authentik.** With `setup.sh --with-authentik`, Authentik
  keeps everyone's sign-in in its own database, `authentik`, in the same
  PostgreSQL, and `akadmin`'s password and its files in
  `/srv/easyrmm/authentik`. The backup guide dumped only EasyRMM's and the
  patching engine's databases. A restore from it therefore started a new,
  empty Authentik: every user, password and second factor gone, a new key
  signing EasyRMM's ID tokens, and users made again refused by EasyRMM,
  whose accounts stay linked to their old identities. The guide now backs
  both up when Authentik is installed, and restores them in order: the
  `authentik` role and database from `authentik-db-init`, then the dump,
  and only then Authentik's first start. It also extracts the data
  directories with `tar --numeric-owner`, so that their owners survive a
  host where the same user names have other numbers. The upgrade guide
  says the same. The restore drill has an Authentik variant
  (`backup-restore.sh --authentik`): the administrator made from
  `setup.sh`'s invitation signs in through Authentik before the backup and
  after the restore, as the same user, with the same signing key.
- **Restoring over a deployment on the same host has its own steps.** The
  restore steps expect an empty data root and an empty PostgreSQL, but
  nothing said how to get there on a host that still has the deployment,
  and *Going back* after an upgrade sent operators straight to them. Run
  over the existing deployment, they overwrite its `.env` and cannot load
  the dumps into the databases already there, and deleting the data root
  to start clean throws away the way back. *Restore in place*, in the
  backup guide, stops the deployment, sets its data root (PostgreSQL's
  data with it) and `.env` aside under a timestamp, restores, and puts the
  set-aside deployment back if the restore fails; it also covers a data
  root that is a mount point. *Going back* points to it. The restore drill
  has an in-place variant (`backup-restore.sh --in-place`, with or without
  `--authentik`), which also checks that the set-aside data root is
  unchanged, puts it back, and checks that what changed after the backup
  returns.
- **The release's agents are the same files the server hands out.** The
  release bundle built them with the commit stamped in and the server's image
  without, so their bytes differed, and a Windows agent an operator signed
  from the release's file would not have matched the server's own build
  (ADR-0049). Both now build with `-buildvcs=false`; built from a clone, the
  two are identical for Linux and Windows.
- **Agents keep working when a server is rolled back.** The server now ignores
  request fields it does not know, instead of refusing the request, and says
  in each heartbeat answer which protocol level it speaks (2). Agents will
  send fields added by later releases only to servers of level 2 or higher,
  so an agent that updated before a rollback is never cut off (ADR-0009,
  "Evolving the protocol"). Malformed requests are still refused.
- `deploy/.env.example` lists `EASYRMM_ACME_DIRECTORY`, which the Compose
  file already passed to the server.
- Taking the database down past migration 12 removed no software jobs:
  row-level security hid them from the migration. It now sees every row.
- Toasts and copy buttons clear their timers when they leave the page. A
  closed toast, or a copy button in a dialog closed straight after copying,
  left a timer that later updated a component already gone; at the end of a
  unit-test file, that update threw `window is not defined` and failed the run.

### Added (from the integration notes, written up in rc.15)

- **Step-up: a fresh second factor before sensitive actions**
  ([ADR-0055](docs/architecture/adr/0055-lets-encrypt-in-one-step.md)). An action that needs it asks for a second
  factor confirmed in the last 5 minutes: an authenticator app's code, a security key or passkey, or a fresh sign-in
  at a provider trusted to enforce MFA; a recovery code or a password is never enough. The console asks in a dialog
  and sends the request again by itself, and **Confirm it is you** on the Account page confirms ahead of time. Each
  attempt is audited (`auth.step_up`) without a code or token.
- **The dev scope, a development-only control** ([guide](docs/operations/dev-scope.md)). `EASYRMM_DEV_SCOPE_ORG`
  limits test agent builds and automatic repairs to one organization, and `EASYRMM_AGENT_STABLE_DIR` holds the
  builds every other organization keeps; unset, nothing changes. So that the server can tell whose build to hand
  out, the agent signs its update download, and `install.sh` and `install.ps1` send the deployment token with their
  downloads.
- **Agent packages: DEB, RPM and MSI** ([ADR-0056](docs/architecture/adr/0056-packages-for-the-agent.md), slices 3
  to 6). DEBs (amd64, arm64), RPMs (x86_64, aarch64) and MSIs (x64, ARM64) carry the release's agent byte for byte
  and run `easyrmm-agent install --package <kind>` when installed and `uninstall --package <kind>` when removed.
  Releases and the server image carry the DEBs; `scripts/release/build-rpm.sh` and `build-msi.sh` build the others.
  The server serves any package in its agent directory at `/api/agent/v1/download/<file>` and lists it in
  `SHA256SUMS` and as `packages` in `GET /api/v1/agent-downloads`. **Add devices** shows the DEB, RPM and `msiexec`
  steps (with Intune and Group Policy notes), except on an address that uses the server's own certificate authority.
- **Installing from a package: the enrollment file**
  ([ADR-0056](docs/architecture/adr/0056-packages-for-the-agent.md), slice 1). `easyrmm-agent install --package
  deb|rpm|msi` installs the agent and enrolls it from `install.conf` (in `/etc/easyrmm-agent/`, or
  `%ProgramFiles%\EasyRMM\Package\Enrollment\`, where the MSI writes its `SERVERURL`, `TOKEN` and `CACERT`), or
  waits for the file, looking every 30 seconds. The file is read only when an administrator made it and only
  administrators can read it (`status` says why otherwise), and is deleted once used. New: `easyrmm-agent
  capabilities` and `uninstall --package KIND [--rollback]`; the agent's Linux unit waits for `time-sync.target`.
- **Agents report how they were installed, and a removal by hand is no longer silent**
  ([ADR-0056](docs/architecture/adr/0056-packages-for-the-agent.md), slice 2). The device page shows the installer
  (DEB, RPM, MSI or the install command) and whether the device has run the server's build; under *When asked* a new
  device updates at its first check-in (*Off* still holds it). `easyrmm-agent uninstall`, which a package's removal
  runs, tells the server: the device shows *Uninstalled* and the notice "Agent removed without a request" opens. A
  removal report nobody asked for no longer deletes the device.
- **Agent settings: the heartbeat interval at every level**
  ([ADR-0058](docs/architecture/adr/0058-signed-settings-that-reach-the-agent.md), slices 1 to 3). The interval (30
  seconds to 5 minutes) is set for the platform, an organization, a site or a device, with *Enforce for everything
  below* and a platform minimum, on a device's **Settings** tab, the **Agent settings** tab of organizations and
  sites and Settings > **Agent settings**. Agents that report `settings.v1` apply it as a signed document; the
  device says *Applied*, *Waiting*, *Not applied* or that its agent does not take settings, and the Devices list
  filters to *Settings not applied*. New permission `device.configure`.
- **The agent's WebSocket channel, off by default**
  ([ADR-0059](docs/architecture/adr/0059-the-agents-websocket-channel.md)). With `EASYRMM_AGENT_CHANNEL=on` (and
  `EASYRMM_AGENT_CONNECTIONS_MAX`, 10000 by default), an agent whose heartbeat answer lists `channel` holds a signed
  WebSocket at `/api/agent/v1/channel`, verifying every frame. It carries job pushes, repair instructions, settings
  after a move, log verbosity and follow instructions, check-in wakes and live log batches; each is stored first,
  and the heartbeat and poll stay the fallback. Agents also report the jobs they take with every heartbeat.
  `EASYRMM_AGENT_CHANNEL=off` in an agent's environment turns it off there.
- **The job key ring, and tripwires for keys and instructions nobody issued**
  ([ADR-0057](docs/architecture/adr/0057-rotating-the-job-key.md), slice 1). The server's job key moves from
  `settings` into a ring of keys with generations; an existing install keeps its key as generation 1, and a server
  from before the ring will not start on the migrated database. Agents report the keys they trust, the authorities
  in their `ca.pem` and every instruction they accepted; a key or an instruction the server never issued is flagged
  and audited. New: `easyrmm-agent trust-key <generation>:<key>`, keys and instructions in `easyrmm-agent status`,
  and `easyrmm-server incident restored`.
- **Rotating the job key from the API and the host** (ADR-0057, slice 2; [guide](docs/operations/job-key.md)). A
  rotation is started (planned, for a move or after a compromise), finished, forgotten, recovered or replaced when
  its seed is lost, through `/api/v1/settings/job-key` (`settings.manage`, step-up) or `easyrmm-server job-key`.
  Agents follow with a signed hand-over and cut-over; no change is made while an upgrade is under way or an older
  server is seen, and a seed no device may still trust is deleted by itself. Each change is audited (`job_key.*`).
- **Settings > Certificates: state, renewal and alerts**
  ([ADR-0055](docs/architecture/adr/0055-lets-encrypt-in-one-step.md), slice 5a). The page shows each certificate's
  state and renewal window, with **Check**, **Retry now** and **Order anyway**; a banner and a platform notice open
  when a certificate is missing or failing. `easyrmm-server tls check` reads the same at the host.
- **DNS-01 challenges** (ADR-0055, slice 5b4). Settings > Certificates keeps DNS provider credentials per zone: RFC
  2136 (BIND, Knot, PowerDNS; TSIG with HMAC-SHA256, -384 or -512) and Cloudflare (API token). Each is sealed,
  tested by creating and removing a TXT record when saved and on **Re-test**, and chosen by zone when a name is
  ordered. Saving, replacing and removing need step-up and are audited; a cloud metadata address is refused as a DNS
  server.
- **Agents check the server's certificate chains themselves** (ADR-0055, slice 5b1). Asked by a trust instruction
  signed with the job key (valid 10 minutes), an agent verifies the server's chains on the computer; an unsigned,
  forged, stale, replayed or mis-addressed instruction is refused and logged. An agent widens its trust (system
  roots plus its CA file) only when a move's target chain verifies. A device's page shows **Certificate trust** and,
  for a device cut off by a certificate it cannot verify, **Reinstall through a remote session**.
- **Agents follow a move of the deployment to a new name**
  ([ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md), slices 3 and 4). A super administrator can move
  agents to another name this server serves (`POST /api/v1/settings/names/move`, and `move-back`, with step-up):
  each agent on an old address gets a move signed with the job key and bound to its own heartbeat, and switches only
  after the new address confirms itself with a key the agent trusts. MeshAgent follows MeshCentral's address when it
  changes.
- **Defender exclusions for the agents, and the agents' file hashes**
  ([ADR-0070](docs/architecture/adr/0070-defender-exclusions-at-install.md); [guide](docs/operations/antivirus.md)).
  The Windows install script and the EasyPatch agent's MSI create each agent's folders, lock them to SYSTEM and
  Administrators and exclude them from Microsoft Defender (path, process, Attack Surface Reduction, Controlled
  Folder Access) before any file arrives. Each agent removes exactly what it added on uninstall and reports on the
  device page whether the exclusions work. Settings > **Agent files** lists every file the server hands out or the
  agents install, with MD5 and SHA-256, beside each device's.
- **MeshAgent's side in the Logs tab.** A device's Logs tab gains the source `meshagent`: service state changes,
  restarts and errors the EasyRMM agent sees, MeshAgent's build from `meshagent -info`, and MeshCentral's view of
  its connection, redacted like the other records.
- **Windows management modules, the roles they need and their permissions**
  ([ADR-0073](docs/architecture/adr/0073-windows-management-modules.md)). Windows agents report their roles and
  features (AD DS, AD CS, DNS, DHCP, file server, print server, Windows Backup, Defender) at start and every 6
  hours, and the console can ask for a rescan; nothing is offered for a role not found. A **Windows modules** tab on
  organization and site pages turns each module on or off, with a site override (audited). Module tabs read by
  themselves and keep fresh while open. New permissions `defender.*`, `ad.*`, `ca.*`, `dns.*`, `dhcp.*`, `shares.*`,
  `print.*` and `backup.*`; Technicians do not get `ca.view`, `dns.view` or `shares.view`.
- **Module actions, parameters and snapshots** (ADR-0073). Module work is one job kind, `winmod`: fixed, versioned
  actions with scripts pinned by SHA-256, typed parameters checked by the server and signed with the script, passed
  on standard input (never the command line; at most 16 KiB, only to agents that list `job.params`), and typed
  results; these jobs are hidden from the Jobs list. Secrets in parameters are sealed until delivery; destructive
  and credential actions need a typed confirmation and step-up. A module's state is kept as a snapshot, and its
  alert kinds come with default policies that can be turned on or off but not edited.
- **Microsoft Defender from the console** ([ADR-0074](docs/architecture/adr/0074-defender-management.md)). A Windows
  device's **Security** tab shows Defender's state, runs scans and signature updates, removes threats, and manages
  the quarantine (restore needs step-up), protection settings, Attack Surface Reduction rules, Controlled Folder
  Access and exclusions; settings Group Policy, Intune or Tamper Protection own are shown locked and never written,
  and EasyRMM's own exclusions cannot be weakened. Alerts from Defender's state and event log come with default
  policies. Sites and organizations get a Security card and tab. New permissions `defender.view_sensitive` and
  `defender.weaken` (Site Administrators and above).
- **Active Directory on a domain controller** ([ADR-0075](docs/architecture/adr/0075-active-directory.md)). A
  **Directory** view shows the domain, its controller, password policy, Recycle Bin, health checks, users, groups
  and computers. Help-desk actions (`ad.helpdesk`, Technicians and above) unlock, enable, disable and reset
  passwords; users and groups are created, edited, moved and deleted, members changed and computers disabled, with
  typed confirmation and step-up where access changes. The domain's powerful accounts and groups are never changed.
  The organization's **Active Directory** card shows each domain's chosen controller and health; alerts for failing
  replication, locked-out accounts and privileged group changes.
- **DNS Server and DHCP Server** ([ADR-0076](docs/architecture/adr/0076-server-role-modules.md)). A server's new
  **Roles** tab shows DNS zones and records to add, change and remove, and zones to create, remove and set for
  dynamic updates; what lets computers find domain controllers is never changed. The DHCP view shows scopes and how
  full they are, reservations, exclusions, options, leases and a scope's changeable address range; a new scope
  starts inactive. Removals, deactivations and changes to clients' gateway or DNS servers need a typed confirmation
  and step-up. New alerts: DNS or DHCP service stopped, scope nearly full, DHCP not authorized.
- **Certificate authority** (ADR-0076). The Roles tab's **Certificate authority** view shows the CA's state,
  certificate, revocation list, requests and published templates; administrators approve or deny requests, revoke
  and reinstate certificates, publish the revocation list and publish or unpublish templates, with the computer's
  name and step-up for the riskiest. Keys and templates are never touched. A weekly read-only check lists ESC1 to
  ESC8 misconfigurations (ESC5 not yet). Alerts: CA certificate expiring, revocation list about to lapse, service
  stopped.
- **File shares and print servers** (ADR-0076). The **File shares** view lists shares, sessions and open files and
  edits share permissions in a dialog; administrators create, change and remove shares and close sessions and files.
  SYSVOL, NETLOGON and shares ending in `$` are never changed, and write access for Everyone, Anonymous Logon or
  Authenticated Users is refused. The **Print** view shows printers, queues, jobs, ports, drivers and Point and
  Print; Technicians pause, resume and cancel, Site Administrators (new `print.view_sensitive`, `print.destroy`)
  also clear queues, remove printers and drivers and restart the spooler. Alerts for stuck queues and a weakened
  Point and Print.
- **Windows Backup on servers** ([ADR-0077](docs/architecture/adr/0077-windows-backup.md)). Windows Server Backup's
  state (runs, targets and space, versions); run now and stop; the policy, to a local volume, a network share or a
  whole disk; restore files to a new folder or over the originals; remove old versions after a preview; install the
  feature. Formatting, overwriting, deleting versions, removing the policy, full backups and installing need
  `backup.destroy` (new, with `backup.view_sensitive`), a typed confirmation and step-up. Six backup alerts and a
  **Backup** card on organization and site pages.
- **Group Policy on a domain controller**
  ([ADR-0083](docs/architecture/adr/0083-group-policy-management-and-editing.md), slice 1;
  [guide](docs/operations/group-policy.md)). The Roles tab lists GPOs, the link tree of the domain, OUs and sites,
  security filtering, delegation, WMI filters and every setting of a GPO (read-only, from `Get-GPOReport`). Through
  Microsoft's GroupPolicy cmdlets and GPMC only, never SYSVOL, GPOs are created, copied, renamed, deleted, linked,
  ordered, enforced, filtered, backed up and restored and inheritance blocked; each change needs step-up and a
  reason and is audited with before and after. New permissions `gpo.view`, `gpo.edit`, `gpo.link`, `gpo.manage`.
- **Group Policy backups and two-person approval** (ADR-0083). A GPO is backed up before every change and its
  backups kept on the server (the newest 20 and anything under 90 days) to restore from the console. A change to a
  Default policy, or at the domain root, the Domain Controllers OU or a site, waits for a second administrator with
  `gpo.edit`, who runs it under their name; Default policies are never deleted, renamed, unlinked or disabled. An
  organization can turn the rules off (audited) or require approval for every change.
- **Windows hardening: apply and undo**
  ([ADR-0054](docs/architecture/adr/0054-hardening-windows-computers-and-servers.md), W2). The registry-valued
  settings of 11 modules (`autoplay`, `wdigest`, `anonymous`, `name-resolution`, `ntlm`, `uac`, `printing`, `winrm`,
  `rdp`, `smb`, `accounts`) are applied and undone by module or setting, each value read back; undo restores what is
  still as EasyRMM left it. The computer undoes an apply itself unless the agent confirms within ten minutes, and an
  apply or undo waits for other hardening or software jobs on the device.
- **The Windows Hardening tab** (ADR-0054, W3). Each module's risk tier and state and each setting's value, owner
  and rules; apply and undo with the tier's confirmation (the computer's name and step-up for tier 3); the guard's
  countdown with **Keep**; the history. Organizations, sites and groups have a Hardening tab summing their Windows
  computers, and the Devices list's *not checked* filter covers Windows.
- **The compliance engine** ([ADR-0078](docs/architecture/adr/0078-compliance-engine.md);
  [guide](docs/operations/compliance.md)). A library of 234 controls written for EasyRMM (every Windows and Linux
  hardening setting) and 13 framework packs, among them NIST SP 800-171 r2, CMMC levels 1 and 2, HIPAA technical
  safeguards and DISA STIG ids, each with licence and provenance. Scans read per-control results from the hardening
  checks, and a requirement rolls up to "checked: all in-scope computers meet", "checked: does not meet" or "not
  assessed", never "compliant". Linux hardening results list each setting by a stable id with current and wanted
  value.
- **More compliance checks** (ADR-0078). 23 Windows checks in seven new hardening modules (sign-in notice,
  inactivity lock, FIPS mode, removable disks, user rights, local administrators, time synchronization, application
  control, Office macros and more) and two Remote Desktop session limits, an SSH session limit and an account
  lockout check on Linux, and 21 read-only checks for domain controllers in a new `dc` module and profile (LDAP
  signing, Kerberos encryption, `krbtgt` age, privileged groups, replication, SYSVOL, directory backup). Windows
  checks with a registry setting can be applied and undone; domain controller checks have no fix.
- **The compliance fix queue and results** (ADR-0078). A control a computer does not meet becomes a queue item with
  a risk tier (safe, can break a workflow, can cut access), fixed through Windows hardening one setting at a time
  under a recorded agreement and checked again; one that can cut access needs the computer's name and step-up, one
  computer at a time. Undo, history, optional second-person approval and accepted risks or deferrals are in. An
  organization's **Compliance** tab, a site card, a computer's Compliance tab, a *Compliance: failing* filter, and
  the alerts **Compliance fix failed** and **Compliance results out of date** show the results.
- **A CMMC assessment workspace** (ADR-0078). Assessments go from draft to in review, approved (frozen) and
  archived, with scope per computer and, per requirement, a statement, who is responsible and evidence; an
  attestation needs step-up and lasts a year. The SPRS score is a range until nothing is unassessed, a plan of
  action board applies 32 CFR 170.21, and the system security plan comes from EasyRMM's template. Exports: OSCAL
  1.1.2 SSP and POA&M, CSV, PDF and a ZIP with SHA-256s; nothing is posted to SPRS. Evidence (64 MiB at most) is
  encrypted, checked on download, audited and replaced, never deleted.
- **Security posture** ([ADR-0082](docs/architecture/adr/0082-endpoint-security-posture.md)). Each Windows and Linux
  computer with the agent gets a posture from hardening and patching (unknown and stale never pass) and a weighted
  score with its reasons: a **Security** column and filter on the Devices list, a card on the Hardening tab and a
  **Security** report with CSV. Disk encryption of the system volume, Defender health and log collection (blocks
  accepted within 24 hours; a computer that never sent logs does not meet) are controls too. Nothing new is
  collected.
- **Event logs on demand** ([ADR-0068](docs/architecture/adr/0068-remote-event-viewer.md), slice 1). An **Event
  logs** tab on Windows devices (new `eventlog.view`, Technicians and above) lists the computer's logs and searches
  them by level, event ID, provider, time and text, showing each event's fields, message and XML in your time, the
  computer's or UTC, through an agent built-in with no PowerShell. The Security log, command lines and scripts need
  `log.view_sensitive` (Organization Administrators, organization-wide only). Every search is audited without its
  text.
- **Collected logs and the log store** ([ADR-0060](docs/architecture/adr/0060-collecting-logs.md), slice 2). The
  collector `easyrmm-agent collect` (on Linux, `collect-unit install`) reads the journal and auditd, or the
  Security, System, Application, Defender and PowerShell logs, removes secrets, and the agent sends sealed blocks to
  a log store of its own (`logs-postgres`, Compose profile `logs`, `EASYRMM_LOGS_DATABASE_URL`): security 365 days,
  operational 90, debug 7, at most 256 MiB per device a day. A device's **Collected logs** tab has a time range,
  sources, search and an hourly timeline; command lines and script text need `log.view_sensitive`.
- **Registry editor, read-only** ([ADR-0067](docs/architecture/adr/0067-remote-registry-editor.md), slice 1;
  [guide](docs/operations/registry-editor.md)). A **Registry** tab on Windows devices (new `registry.view`; results
  also need `job.view_sensitive`) browses both registry views, reads every value type, searches a subtree within
  bounds and exports a key as `.reg` or JSON, through an agent built-in with no PowerShell. `SAM`, `SECURITY` and
  the agents' own keys are refused, values named like secrets are masked, and each read is audited. A poll's answer
  holds at most 8 runs and 6 MiB, and a run delivered five times without starting fails.
- **Saved RDP credentials** ([ADR-0079](docs/architecture/adr/0079-saved-rdp-credentials.md)). A person can save an
  RDP login for a device, sealed with the server key, and connect with it; the password is never shown again and
  never reaches the browser or MeshCentral's database. Saving and using one need step-up, each use is audited, and
  the remote desktop page asks how to sign in when one is saved. New permission `device.rdp_credentials.save`
  (Technicians and above). MeshCentral's own "remember credentials" is forced off.
- **Quick Assist** ([ADR-0080](docs/architecture/adr/0080-quick-assist.md);
  [guide](docs/operations/quick-assist.md)). A technician gives a user a one-time link (**New link** makes one in
  one click) whose page offers a program carrying a signed one-hour ticket. The runner asks first, shows a six-digit
  code the technician types to accept, and removes its folder at the end. A **Quick Assist** section lists requests,
  sessions and links; a link lasts 24 hours by default (Settings > **General**). Until code signing exists only test
  links are made unless `quickassist.link_mode` says otherwise. New `quickassist.*` permissions and audit records.
- **Quick Assist limits** (ADR-0080). A session ends after 30 minutes without activity, and a technician can extend
  a running session once from Active sessions. Permanent links unused for 90 days are marked stale and revoked after
  180. The idle limit, session length, retention, download rate, waiting cap and permanent link cap are set in
  Settings > **General**.
- **Quick Assist: patching during an elevated session** (ADR-0080). For an organization linked to EasyPatch, an
  elevated session gets a single-use, one-hour enrollment token once the technician accepts, and the runner starts
  the EasyPatch agent found beside it in an ad-hoc mode in the session's folder. At the end it stops the agent and
  removes its folder and registry key, and the server revokes the token and the endpoint it made in the patching
  engine.
- **The keystore and BitLocker key escrow** ([ADR-0081](docs/architecture/adr/0081-the-keystore.md), slice 1;
  [guide](docs/operations/keystore.md)). A keystore container with no network holds the key that protects recovery
  keys, sealed to the host's TPM (or a passphrase; a key file only if chosen), never in the server or its backups;
  `./scripts/easyrmm-keystore init` shows a recovery code once and wraps nothing until a restore has been proved.
  Windows agents read their BitLocker recovery passwords through WMI, seal them to the organization's key and send
  them; the device page shows each volume's key as missing, pending, verified, stale or in conflict.
- **Reading a recovery key** (ADR-0081, slice 2). A holder of the new **Recovery Key Reader** add-on role gives a
  reason, confirms with step-up and sees the key once for 60 seconds, never cached, listed or logged; the
  organization's administrators are told who read which key and why. The keystore limits reads (10 an hour and 50 a
  day per organization) and keeps a hash-chained log, checked hourly against the audit log. An optional two-person
  rule has a **Recovery Key Approver** approve each read within 10 minutes.
- **Keystore alerts and pages, and LUKS escrow** (ADR-0081, slice 3). The keystore raises alerts (unreachable,
  sealed over 15 minutes, TPM policy changed, key file, recovery not verified, key version overdue, conflicting
  escrow) that close by themselves and can be resolved in the console. Settings > **Keystore** and an organization's
  **Recovery keys** tab are new. Where an organization turns LUKS escrow on (off by default), a Linux agent adds,
  verifies and escrows its own key slot on a LUKS2 volume it can unlock by itself, and never removes a volume's last
  slot.
- **Turning BitLocker on, and keys replaced after a read** (ADR-0081, slice 4). **Turn on** for a volume *Not
  encrypted* (new `device.bitlocker.manage`) asks for the computer's name and step-up; the TPM protector is added
  and encryption starts only once the keystore verified the new recovery password, and domain controllers are
  refused. Ten minutes after a key is read the agent adds a new one, escrows and verifies it, then removes the old
  one. The keystore's key and an organization's escrow key can be rotated.
- **Notification channels** ([ADR-0053](docs/architecture/adr/0053-one-notification-sender.md), slice 3;
  [guide](docs/operations/notifications.md)). Organization administrators (new `notification.manage`), and super
  administrators for the platform's shared channels, add, test, turn off and delete email and signed webhook
  channels on Settings > Notifications and an organization's Notifications tab. One sender retries for 24 hours,
  with 600 messages an hour per organization and a delivery log. An organization's webhook must be HTTPS and never
  loopback, metadata, reserved or the server; a private address needs a super administrator's approval.
- **Notification rules, incidents and maintenance windows** (ADR-0053, slice 4). Rules send device alerts and
  notices to channels, filtered by organization, site, group, kind of device, severity and condition, at once or
  after a wait, with reminders, resolutions and acknowledgements. An incident keeps one ID until resolved. Sites get
  maintenance windows (weekly or once), outages go out as one message per site, people can get digests, and sending
  is held when most of the fleet goes silent at once. A device has a kind, reported by the agent or set with
  `monitoring.manage`.
- **Scheduled tasks: maintenance windows, stagger and online devices only**
  ([feature plan](docs/architecture/feature-plan-msp.md), feature 11). A site's maintenance window is for
  notifications, tasks or both; a task given one is skipped, and audited, outside it. A task can spread each site's
  devices over up to 24 hours and reach only devices whose agent is online; each batch checks the window, the owner's
  permissions and the script again. A window that tasks use cannot be deleted.
- **Scheduled tasks: more actions** (feature 11). A task runs a script, installs, updates or uninstalls software,
  restarts or shuts down, or starts, stops or restarts a service, on the platforms the step fits; the owner's
  permission is checked again at each run. Restarts and service actions run EasyRMM's own fixed scripts, one at a
  time per device with hardening and software jobs. A restart or shutdown opens no offline, remote access or agent
  silent alert for its expected time, and the Jobs list filters to *Restarts and services*.
- **Settings > Deployment** ([ADR-0052](docs/architecture/adr/0052-the-host-updater.md), feature 4b). Super
  administrators see the version, the host updater's state, the attempt in progress or the last one and the rollback
  window, and a bar shows across the console during an attempt or a hold. **Upgrade** and **Roll back** file an
  audited request in `${EASYRMM_DATA_ROOT}/updater/requests`, which Compose mounts for the server; the updater in
  this release does not read them yet.
- **A page for each device group, and Install and People tabs**
  ([ADR-0072](docs/architecture/adr/0072-what-each-page-shows.md)). Each device group has a page (`/groups/:id`)
  with its devices and a Settings tab that holds group-wide verbose agent logging, moved from the device's Logs tab,
  which links to it. Organization and site pages gain an **Install** tab (Add devices for that scope) and
  organizations a **People** tab (their users); tabs show by the permission held at that organization or site.

### Changed (from the integration notes, written up in rc.15)

- **Settings move to the level they belong to** (ADR-0072). Shared alert policies are in Settings > **Alert
  policies**, an organization's and a site's on their pages' **Alert policies** tab. Patch policy, tags, the monthly
  report schedule and automatic agent install move to the **Patching** tab of organizations and sites
  (`patch.configure`); Settings > Patching keeps the server-wide items and gains the Engine view. A device chosen in
  the Patching tree opens its own page (`/patching/devices/:id`). Old URLs redirect.
- **Certificates are obtained by CertMagic and kept in the database** (ADR-0055, slice 5a). Certificates for the
  names in `.env` are ordered and renewed with ACME Renewal Information and stored sealed in the database, not in
  `<data dir>/acme`; an upgrade imports autocert's account and certificates and orders nothing. `EASYRMM_ACME_EMAIL`
  is optional and `setup.sh` no longer asks for it; new `EASYRMM_ACME_CA_FILE` and `EASYRMM_LISTEN_MESH_CERT`.
  MeshCentral reads its certificate from a loopback listener of its own and restarts once at the upgrade.
- **One Repair button** ([ADR-0069](docs/architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md)). The
  device page's three repair buttons become one **Repair**, which first says which agent is down and which running
  agent repairs it (`GET /api/v1/devices/{id}/repair-plan`; `POST .../repairs` no longer takes a `target`). A
  repair's diagnostics appear, redacted, in the device's Logs tab, which is now strictly newest first across
  sources.
- **Removing a Windows device leaves other MeshAgents alone**
  ([ADR-0071](docs/architecture/adr/0071-our-meshagent-alongside-others.md);
  [guide](docs/operations/removing-our-meshagent.md)). EasyRMM no longer asks MeshCentral to uninstall a Windows
  device's MeshAgent, so another MeshAgent's Diagnostic Agent is never removed; removing EasyRMM's MeshAgent also
  deletes its `Uninstall\EasyRMMMeshAgent` registry key, and no other MeshAgent's.
- **The EasyPatch agent's folders are locked down** (ADR-0070). Its data folder is made with its access list in one
  step and a folder that cannot be trusted is moved aside; the program folder gives Users read and execute only.
  winget and msiexec work in `%ProgramData%\EasyPatch\work` and the service extracts under
  `%ProgramData%\EasyPatch\bundle`. New: `EasyPatch.Agent.exe defender add|remove|status`.
- **Windows jobs start inside their job object** ([ADR-0060](docs/architecture/adr/0060-collecting-logs.md), slice
  0). A run, built-ins included, is in its job object before its first instruction, and is refused with the reason
  if the job object cannot be made or assigned.
- **Online and monitoring follow each device's heartbeat interval** (ADR-0058). A device is online for three of its
  own intervals, metric samples follow the interval, and a one-minute processor, memory or disk window judges 72
  seconds of measurements. An alert policy's page lists the devices that wait longer because of their interval.

### Fixed (from the integration notes, written up in rc.15)

- **Running `install.sh` again restarts the agent when its program changed.** Over an enrolled Linux machine the
  installer now restarts the service when it installed a different build and prints the version that runs; the same
  build restarts nothing.

## [1.0.0-rc.4] - 2026-11-21

The fourth release candidate: devices can be removed from the console with
their agents, and operators can sign the Windows agent with their own
certificate. Patching engine 1.12.1.

### Added

- **Removing a device.** **Remove** on a device's page (Site
  Administrators and above) has its agents uninstall themselves: with its
  next heartbeat the EasyRMM agent gets a signed instruction, starts its
  uninstaller outside its service, removes its service, MeshAgent and
  itself, and confirms; EasyRMM then deletes the device, the patching
  engine has the EasyPatch agent uninstall itself, and MeshCentral forgets
  the device. Until the agent confirms, the device shows *Removing* and
  the removal can be cancelled. If the agent cannot remove itself, the
  device shows why, with **Ask again** and **Remove anyway**. A device
  removed by force that comes back within 90 days is still told to
  uninstall itself. Devices with no EasyRMM agent are removed at once.
  ([Removing a device](docs/deployment/agents.md#removing-a-device),
  ADR-0050.)
- **Removing an endpoint only the patching engine has.** Patching →
  Overview's list of endpoints with no EasyRMM device has **Remove**: the
  EasyPatch agent uninstalls itself and the engine stops patching the
  endpoint.
- **Signing the Windows agent with your own certificate.** **Settings →
  Agent updates** offers the server's Windows agent builds to download,
  sign with your own code signing certificate and tools, and upload. The
  server checks that each upload is its own build with only an
  Authenticode signature added, then hands it out in place of the
  unsigned build; agents update to it. The page shows the signer, the
  thumbprint and whether the signature has a timestamp. **Hand out signed
  Windows builds only** keeps Windows computers on signed builds after an
  upgrade, until the new builds are signed; devices show *Waiting for a
  signed build*. EasyRMM never holds your key.
  ([Signing the Windows agent](docs/deployment/agents.md#signing-the-windows-agent),
  ADR-0049.)

### Fixed

- **`easyrmm-agent uninstall` on Linux left an empty
  `/usr/local/lib/easyrmm-agent` folder.** It is removed with MeshAgent.
- **The patching overview's list of endpoints with no EasyRMM device** drew
  the line under its description only part of the way across.

## [1.0.0-rc.3] - 2026-11-21

The third release candidate: the patching engine keeps only what EasyRMM
reaches, the console loads faster, and fixes from the first real
deployment. Patching engine 1.12.0.

### Changed

- **The patch policy's delay hints say what the engine does.** A delay
  counts from when an update first appears on any device, not from its
  release; the delay for security updates covers security updates only
  (critical updates take the other delay), and definition updates are never
  delayed. A device's policy shows "7 days after first seen".
- **Messages call the engine the patching engine.** A failed EasyPatch agent
  install on a device's page, and the patching engine's alerts and events,
  no longer call the engine "EasyPatch"; the EasyPatch agent keeps its name.
- **The console fetches each page when it is first shown.** The script the
  browser loads first went from 618 kB to 75 kB (plus the libraries, which
  browsers keep across upgrades). If a page cannot be fetched because
  EasyRMM was upgraded while the console was open, the console reloads
  once to get the new version; if it still cannot, it says so and offers
  **Reload**.

### Removed

- **What only EasyPatch's own console reached**
  ([ADR-0048](docs/architecture/adr/0048-the-engine-keeps-what-is-reached.md)).
  The patching engine no longer keeps deployment codes, enrollment requests
  waiting for approval or their install scripts, and a migration drops
  their tables. The EasyPatch agent enrolls only with the single-use token
  EasyRMM gives it; an older agent installed with a code is refused with
  `deployment_codes_retired`. Engine routes EasyRMM never calls go too, as
  do the "Enrollment waiting for approval" patching alert and the restart
  dialog's fallback for engines before 1.10.0.
- **The check for the engine's scheduled-installs capability.** EasyRMM
  ships with its engine, so the install dialog always offers a later time,
  and `canSchedule` and the engine's `capabilities` leave the API.

### Fixed

- **The agent stops a package manager gently.** An `rpm` query, or an
  `apt-get` or `dnf` install of the EasyPatch agent, that ran past its
  deadline was killed outright, which can leave the package database locked
  or, with RHEL 8's Berkeley DB, needing recovery. It is now asked to stop
  (SIGTERM) and killed only if it has not stopped 10 seconds (a query) or 30
  seconds (an install) later.
- **A damaged RPM database is named.** When `dnf` cannot install the
  EasyPatch agent because the machine's RPM database cannot be opened
  (`DB_RUNRECOVERY`, `rpmdb open failed`), the device's install status says
  to run `rpm --rebuilddb` as root and install again. Found on the first real
  deployment, on a RHEL 8.10 machine whose database was already damaged when
  it enrolled.
- **Sign-in says when no passkey answered.** When the browser's passkey or
  security key prompt ended without a key, sign-in and the second factor
  showed nothing, so a password manager that did not open (locked, or
  updated since the page loaded) looked like a page that ignored the click.
  They now say no passkey or security key answered and suggest reloading the
  page. Browsers report a closed prompt the same way, so it is a note, not an
  error.
- **The patching engine sorts agent versions as versions.** Its endpoint
  list, sorted by agent version, put 1.10.0 before 1.9.0. It now compares the
  numbers, in the database so that paging stays right.
- **The patching engine refuses a null list from an agent.** An agent
  request that sent `null` for a list, such as `"activeJobIds": null`, got a
  server error; it now gets `400 validation_failed` naming the list.
  EasyPatch agents never send one.
- **Software on Windows treats a missing package as Linux does.**
  *Uninstall* of a package that is not installed now succeeds with winget
  and Chocolatey, as the guide says, instead of failing; *Update* of one
  fails with exit code 3 and says it is not installed; a winget *Install* of
  an ID the `winget` source does not have says so. Chocolatey's check uses
  its own list of installed packages, so `choco` does not run.
  The guide also said winget's *Install* leaves an installed package as it
  is; winget updates it when a newer version exists, and the guide now says
  so.

## [1.0.0-rc.2] - 2026-11-20

The second release candidate, with what the first real deployment of
rc.1 found. Patching engine 1.11.1.

### Added

- **Show a token's install commands again.** Under Devices → Add devices,
  an active deployment or approval token has **Show install commands**,
  which opens the same install steps as when it was created. The server
  keeps each new token sealed with its encryption key, bound to the token;
  only people who manage the token can show it, only while it can still add
  devices, and each time is in the audit log (`enrollment_token.reveal`,
  `approval_token.reveal`). Tokens created before this release keep only
  their hash and say so (ADR-0047; migration 00024).

### Fixed

- A device approved in the console no longer shows twice for a few seconds.
  Its agent installs MeshAgent, and MeshCentral reported the new node before
  the agent's next heartbeat claimed it, so the node was listed as a
  discovered device of its own until the two were merged. A node no device
  claims now waits two minutes (two heartbeats) before it is recorded as
  discovered; a MeshAgent installed by hand shows up after that wait.

## [1.0.0-rc.1] - 2026-11-20

EasyRMM's first release candidate, for testing on a real server before
1.0.0: self-hosted remote monitoring, management and patching for MSPs, in
one Docker Compose deployment on host networking. Its patching engine,
EasyPatch's server, is built from the same commit and released with it as
version 1.11.0. Source-available under [FSL-1.1-ALv2](LICENSE.md).

### Added

- **Endpoints and the agent**
  - The EasyRMM agent for Windows (x64, ARM64) and Linux (x86-64, ARM64,
    ARMv7, x86), installed with one PowerShell or shell command from
    **Devices → Add devices**; it installs MeshAgent too.
  - Deployment tokens per site, or one approval token for every customer,
    with each computer approved into a site in the console.
  - Outbound HTTPS only: a signed heartbeat every minute, jobs by long poll.
  - Agent updates a few devices at a time (**Settings → Agent updates**),
    rolled back when a new build crashes or cannot reach the server.
- **Remote access**
  - Remote desktop, terminal and files, and RDP to Windows devices, through
    MeshCentral 1.3.1 behind EasyRMM's gateway; each session authorized and
    audited, RDP credentials never stored.
- **Inventory, monitoring and alerts**
  - Hardware, operating system, network and installed software; processor,
    memory, load and disk use charted on each device's page.
  - Alert policies for offline devices and processor, memory or disk use;
    alerts acknowledged and resolved in the console.
- **Scripts, jobs and software**
  - A script library (PowerShell, cmd, Bash, sh, Python 3) at shared,
    organization and site level; jobs on up to 500 devices, with output.
  - Software installed, updated and uninstalled through winget, Chocolatey,
    apt-get, dnf, yum or zypper, on one device or many.
  - A warning on scripts that install updates themselves and so bypass
    patch policies and maintenance windows.
- **Reports**
  - Device inventory, installed software, device health and alert history,
    in the console or as CSV.
  - Patch compliance with its trend, patch installations, and monthly patch
    reports: PDFs made by hand or on a schedule, downloaded or emailed.
- **Patching**
  - The patching engine in every deployment, on loopback with its own
    database; EasyRMM keeps its organizations and sites in step.
  - The EasyPatch agent for Windows (Windows Update, winget application
    updates) and Linux (apt, dnf), installed by the EasyRMM agent on chosen
    devices or across an organization (**Settings → Patching engine**).
  - **Patching**: what needs attention, worst first; devices; every update
    with its CVEs and known exploitation (CISA KEV); jobs and alerts; scans,
    installs, holds, restarts and retries across devices.
  - A device's **Patches** tab: install preview, exclusions, removing a
    Windows update, restarts, messages to users, the agent's version, the
    policy in effect with each value's layer, and stopping patching.
  - Patch policies for the default, organizations, sites, tags and devices:
    maintenance windows, delays, categories, restarts, Windows Update.
  - **Settings → Patching**: tags, report schedules, engine settings, OS
    lifecycle dates, agent packages, alert rules, notification channels
    (email, Slack, Microsoft Teams, webhooks) and the engine's audit log.
- **Organizations, users and sign-in**
  - Organizations (each with a time zone), sites and device groups; five
    built-in roles, Super Admin for the whole server and the others per
    organization or site.
  - Sign-in with a password and a required second factor (authenticator
    app with recovery codes, security key or passkey), or a passkey alone.
  - Single sign-on with OpenID Connect (**Settings → Single sign-on**);
    Authentik as an install option (`setup.sh --with-authentik`); a
    one-time recovery link from `easyrmm-server recover`.
  - A hash-chained audit log, forwarded to syslog or a SIEM if wanted
    (**Settings → Audit forwarding**).
- **Deployment**
  - One Docker Compose deployment on host networking: only EasyRMM's server
    listens publicly; MeshCentral, the patching engine and PostgreSQL on
    loopback ([guide](docs/deployment/docker.md)).
  - TLS by Let's Encrypt, your own certificate, the server's own CA, or
    NGINX in front ([guide](docs/deployment/nginx.md)).
  - Access by IP address beside the DNS name, or by IP alone; install
    commands by IP pin the server's key.
  - Backup and restore ([guide](docs/operations/backup-restore.md)) and
    upgrades ([guide](docs/operations/upgrading.md)).
  - Importing a standalone EasyPatch server (1.4 to 1.10) from its backup;
    its agents keep working ([guide](docs/operations/import-easypatch.md)).
- **Releases**
  - One release from one commit: server and engine images for amd64 and
    arm64, and a deployment bundle pinning both by digest, with the EasyRMM
    agents and `SHA256SUMS`.

### Security

- Tenant isolation in PostgreSQL by forced row-level security.
- Passwords hashed with Argon2id; secrets sealed with AES-256-GCM.
- Agent requests signed with each device's Ed25519 key; jobs and agent
  updates signed with the server's job key, pinned at enrollment.
- Remote sessions only with a grant for one device and session type; no
  TCP or UDP tunnels through agents.
- The patching engine accepts only EasyRMM's signed statements (30 seconds,
  one request) and its agents' signed requests.
- EasyPatch agent packages are signed with the release key, and the agent
  installs nothing else; it cannot run commands.
- Images and release files attested (Sigstore) with SBOMs and provenance,
  and scanned with Trivy ([CODE_SIGNING.md](CODE_SIGNING.md)).
- A security review of sign-in, the agent channel, remote access and tenant
  isolation ([findings](docs/security/security-review.md)).

### Known limitations

- No MSI, DEB or RPM packages of the EasyRMM agent: install commands only.
- No Authenticode signature on `easyrmm-agent.exe` or EasyPatch agent MSIs.
- Email and webhook notifications for patching alerts only, not device
  alerts; not yet tested against a real mail server or webhook receiver.
- No agent WebSocket channel: jobs arrive by long polling. Script output is
  not streamed, and scripts cannot be scheduled.
- Devices cannot be moved, renamed or removed in the console yet. No
  inventory history, scheduled device reports or software catalog.
- Not yet run end to end on a real Windows machine: RDP, the winget and
  Chocolatey scripts, undoing a crashing agent update, the ARM64 agent.
- No Windows update has yet been installed through EasyRMM on a real
  machine (the test machines had none missing); nor removing an update,
  messages to users, restart modes other than the countdown, or policy
  changes applied on Windows.
- The macOS EasyPatch agent is experimental and not released.
- Single sign-on has no group-to-role mapping, SAML or just-in-time
  accounts, and has not been tried with Entra ID, Google, Okta or Keycloak.
  The Authentik option has run only on an install addressed by IP.
- Security keys and passkeys need a DNS name and have not been tried with a
  physical key.
- One patching engine API instance per deployment; it cannot reach webhooks
  on the server's own subnet. The Linux EasyPatch agent needs systemd.
- EasyPatch's standalone console is not part of EasyRMM. The import needs
  an engine with no agents yet, and is tested only from EasyPatch 1.10.0
  with a Linux agent.
- The `internal` certificate authority has no name constraints: install it
  only on technicians' computers.
- Inviting an address that has an account on the server says that it
  exists ([roles](docs/security/rbac.md)).
- No outside penetration test yet.
