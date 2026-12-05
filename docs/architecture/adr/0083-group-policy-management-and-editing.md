# ADR-0083: Group Policy management and editing

* Status: Proposed (2026-11-26). Amendments 40 to 44 (2026-12-04): preference types with nested XML, name resolution policy, connection security rules, delegation changes, AppLocker and Folder Redirection, run against a throwaway GPO on the test domain (amendment 44 says what was proven and what was found). Slice 1 built (2026-11-26). Slice 2 built (2026-12-03): the registry editor (policies and
  preferences by key), the ADMX/ADML engine with the chunked copy of the controller's PolicyDefinitions, the catalogue cache, the
  `Registry.pol` reader, search, the settings diff, affected counts and modeling (RSoP for a real computer is not built, see the
  slice 2 amendments, part 2). Slice 3 built (2026-12-03): Security Settings, advanced audit policy and scripts through backup, typed edit of the copy and Import-GPO (not yet run on a domain). Slice 4 built (2026-12-03): the firewall through Microsoft's NetSecurity GPO session (not yet run on a domain). Slice 5 built (2026-12-03): Group Policy Preferences items and item-level targeting, in existing preference files (not yet run on a domain). Slice 6 built as far as no domain allows (2026-12-03): every other area is classified, read-only or not built, with the console saying which. Slice 7 built (2026-12-03): the local policy editor for Security Settings and, off a domain, for registry-based policy through IGroupPolicyObject (amendment 36, not run on Windows yet). Amendments 35 to 39: the firewall import route, RSoP of a real computer, new preference items and files, and the `gpo_affected` site fix.
* Asked for by the owner (2026-11-26): "What are the chances of full Group
  Policy Editor as well? And I mean full, anything they can do in the
  windows UI they can do in the WebUI?" On writing the policy files
  directly: "idk how I feel about direct sysvol write, is there
  alternatives? is there not an API or something like that." Those words
  are the only owner decisions here. Everything marked *decided in review*
  is the writer's call and the owner can overturn it.
* Builds on: [ADR-0073](0073-windows-management-modules.md) (the framework:
  `winmod` actions, `params` on standard input, pinned scripts, roles,
  toggles, permissions, step-up, audit, `modules.Allowed`);
  [ADR-0075](0075-active-directory.md) (the AD module: one controller per
  domain chosen by a fixed rule, receiving every write; the SYSTEM-identity
  question and its per-request credential fallback; the protected-target
  guard; paged reads), which excluded Group Policy on purpose and which this
  ADR follows for everything about the controller;
  [ADR-0064](0064-remote-powershell-management.md) (jobs, the script runner,
  output limits); [ADR-0072](0072-what-each-page-shows.md) (where the view
  and the card go); [ADR-0055](0055-lets-encrypt-in-one-step.md) (step-up);
  [ADR-0070](0070-defender-exclusions-at-install.md) (the agent's protected
  work folders).
* Amends: ADR-0073 (one new role, `gpmc`, and the `gpo.*` permissions) and
  ADR-0075 (its "Group Policy excluded" line: Group Policy is now a module of
  its own, and the AD module is unchanged).

## Context

The owner wants the console to do what the Group Policy Management Console
(GPMC) and the Group Policy Management Editor do, "full", for the domains the
MSP looks after, and a local policy editor for computers outside a domain.

ADR-0075 left Group Policy out because a GPO is two stores that must stay in
step: an object in Active Directory (`CN=Policies,CN=System`) and a folder
under `SYSVOL` (`\\<domain>\SYSVOL\<domain>\Policies\{GUID}`), with version
numbers in both and a list of client-side extension GUIDs on the AD object
that tells clients which files to process. A tool that writes the folder
itself must also bump both version numbers and keep the extension lists
right, or clients silently skip the change. The owner does not want
EasyRMM writing SYSVOL itself, and neither does this ADR.

What ADR-0073 and 0075 already fix, and this ADR does not reopen: the agent
runs jobs as SYSTEM; a module is fixed PowerShell embedded in the server,
pinned by hash, run as a `winmod` job with parameters as JSON on standard
input; one controller per domain does the work; destructive actions need
step-up and a typed confirmation; every action is audited.

## Decision

### In short

1. EasyRMM **never writes SYSVOL, and never writes a GPO's Active Directory
   attributes**. It calls only Microsoft's own APIs, on a domain controller
   (or a member server with GPMC installed). Section 1 lists them.
2. There are **three write paths**, in order of preference: management
   cmdlets (section 2), the registry-policy API (section 3), and a GPO backup
   edited in a staging copy then imported with `Import-GPO` (section 4). A
   fourth, the NetSecurity cmdlets' GPO session, serves the firewall
   (section 4, *Windows Firewall*).
3. **What no supported API can write is read-only** in EasyRMM, and the
   console says so (section 5).
4. **Safety is the product**: an automatic backup before every change with
   one-click restore, a diff before saving, "computers and users affected",
   step-up, a reason, an audit row with the diff, two-person approval where
   it matters, `devscope.Allowed`, four permissions, and a guard on the two
   Default policies (section 7).
5. The **local policy editor** for computers outside a domain uses the same
   registry-policy API and `secedit` (section 6).
6. Seven slices, each verified on the test domain, in a test OU only
   (*Slices* and *Testing*).

### 1. The APIs, and what Microsoft documents

Sources, all Microsoft Learn: the
[GroupPolicy module](https://learn.microsoft.com/en-us/powershell/module/grouppolicy/)
(part of RSAT or a controller's GPMC; Microsoft recommends Windows
PowerShell 5.1 for it, so the scripts run in `powershell.exe`, not the
`pwsh` of ADR-0064); [`Import-GPO`](https://learn.microsoft.com/en-us/powershell/module/grouppolicy/import-gpo);
[`Set-GPRegistryValue`](https://learn.microsoft.com/en-us/powershell/module/grouppolicy/set-gpregistryvalue);
[`IGroupPolicyObject`](https://learn.microsoft.com/en-us/windows/win32/api/gpedit/nn-gpedit-igrouppolicyobject);
[`IGroupPolicyObject::Save`](https://learn.microsoft.com/en-us/windows/win32/api/gpedit/nf-gpedit-igrouppolicyobject-save);
[Back up and restore Group Policy](https://learn.microsoft.com/en-us/windows-server/identity/ad-ds/manage/group-policy/group-policy-backup-restore);
the [NetSecurity module](https://learn.microsoft.com/en-us/powershell/module/netsecurity/)
(`Open-NetGPO`, `Save-NetGPO`).

**The GroupPolicy module has these 25 cmdlets and no others**: `Backup-GPO`,
`Copy-GPO`, `Get-GPInheritance`, `Get-GPO`, `Get-GPOReport`,
`Get-GPPermission`, `Get-GPPrefRegistryValue`, `Get-GPRegistryValue`,
`Get-GPResultantSetOfPolicy`, `Get-GPStarterGPO`, `Import-GPO`,
`Invoke-GPUpdate`, `New-GPLink`, `New-GPO`, `New-GPStarterGPO`,
`Remove-GPLink`, `Remove-GPO`, `Remove-GPPrefRegistryValue`,
`Remove-GPRegistryValue`, `Rename-GPO`, `Restore-GPO`, `Set-GPInheritance`,
`Set-GPLink`, `Set-GPPermission`, `Set-GPPrefRegistryValue`,
`Set-GPRegistryValue`. The module has **no cmdlet for WMI filters**, for the
GPO's status flags, or for a GPO description. Those go through the GPMC COM
object model (`GPMgmt.GPM`, in `gpmgmt.dll`: `IGPMGPO` for `SetWMIFilter`,
`SetUserEnabled`, `SetComputerEnabled`, `Description`; `IGPMDomain` for
`CreateWMIFilter` and `SearchWMIFilters`; `IGPMRSOP` for modeling). The
writer did not re-read each COM page; the slice 1 first step lists each
member used on the test domain and records the result (section 9).

**Which controller.** The cmdlets take `-Server` and, when it is absent,
contact the domain's PDC emulator (documented on each cmdlet's page). Every
call passes `-Server` explicitly with the controller ADR-0075 chose, so all
writes for a domain reach one controller and the directory's multi-master
conflicts cannot arise between our own calls.

**Which identity.** Same open question as ADR-0075 section 3, with the same
answer: SYSTEM on a controller reaches the directory as the computer account,
which is not a Domain Admin and may not be allowed to create or change a GPO.
This is **go or no-go for every write, decided at the first real-controller
step of slice 1**. If SYSTEM cannot write, ADR-0075's designed fallback
applies unchanged: a per-request credential typed in the step-up dialog,
sealed as a `winmod_job_secrets` row, used for that one job through
`-Credential`, never stored or reused. In the directory's own audit the
subject is then the typed administrator; with SYSTEM it is the controller's
account. EasyRMM's audit row is the only record of who asked, and the console
says so.

### 2. Management: the GPMC API

Fixed actions, all through the cmdlets above, never through raw LDAP:

| Area | Actions | Through |
|---|---|---|
| GPOs | list, read, create (blank or from a Starter GPO), copy, rename, delete | `Get-GPO`, `New-GPO`, `Copy-GPO`, `Rename-GPO`, `Remove-GPO`, `Get-GPStarterGPO` |
| Links | add, remove, order, enabled, enforced, block inheritance, read inheritance of an OU, domain or site | `New-GPLink`, `Remove-GPLink`, `Set-GPLink`, `Set-GPInheritance`, `Get-GPInheritance` |
| Filtering and delegation | security filtering (apply group policy), delegation (read, edit, edit and delete, custom), WMI filters | `Get-GPPermission`, `Set-GPPermission`; GPMC COM for WMI filters |
| Status | user part and computer part enabled or disabled, description | GPMC COM (`IGPMGPO`) |
| Backup and restore | back up one or all, restore, import, copy between domains with a migration table | `Backup-GPO`, `Restore-GPO`, `Import-GPO`, `Copy-GPO` |
| Reports | every setting of a GPO, as XML, shown in the console; HTML for download | `Get-GPOReport` |
| Modeling and results | "what would apply" for a user and computer in an OU; "what applied" to a device | GPMC COM `IGPMRSOP` (planning mode); `Get-GPResultantSetOfPolicy` or `gpresult /x` run by the device's own agent |
| Refresh | ask devices to refresh policy now | `Invoke-GPUpdate` |

**Read-only "every setting" view (slice 1).** The XML from `Get-GPOReport` is
parsed on the server into a tree (Computer and User configuration, each
extension, each setting with its state, value and scope) and shown beside a
search box. This is also the diff's "before" for settings the editor cannot
edit yet, and it is how the read-only parts of section 5 are shown. The
report is the only source for reading, so what the console shows is what
Microsoft's own report engine says.

Link order, enforcement and the other link properties are changed one link at
a time, each its own audited action. Deleting a GPO, removing a link and
changing security filtering are destructive: typed confirmation as well as
step-up.

### 3. Registry-based settings: the editor's own API

All of Administrative Templates (computer and user) and registry
preferences go through the same layer the Group Policy Management Editor
uses.

* **Policy settings**: `Set-GPRegistryValue` (keys under `HKLM` for Computer
  Configuration, `HKCU` for User Configuration; types String, ExpandString,
  Binary, DWord, MultiString, QWord; list values are String or ExpandString
  only; `-Disable` writes the "delete this value on the client" marker;
  `-Additive` keeps existing list values), `Remove-GPRegistryValue` (returns a
  setting to Not Configured), `Get-GPRegistryValue` (read). **Preferences**:
  `Set-GPPrefRegistryValue`, `Remove-GPPrefRegistryValue`,
  `Get-GPPrefRegistryValue`. All of these are documented to be the supported
  way to change registry-based policy.
* **When a cmdlet cannot do it**: the COM interface `IGroupPolicyObject`
  (gpedit.h; `OpenDSGPO` to open the GPO, `GetRegistryKey` for the root of
  the Computer or User policy hive, `Save`). The editor's own `Save` takes
  `bMachine`, `bAdd`, the registry extension GUID and the snap-in GUID,
  writes the `.pol` file, and updates the GPO's version number. The interface
  is documented as not supporting multithreaded use and as needing
  `Gpedit.dll`; the script uses one thread and one open object at a time.
* **Versions and extension GUIDs.** With either route Microsoft's code, not
  ours, writes `Registry.pol`, raises the user or computer version number in
  AD and SYSVOL, and records the registry extension's GUID on the AD object.
  Our scripts never name a version or a GUID except `Save`'s documented
  registry-extension argument, and a test (section 9) proves that after each
  edit the AD version equals the SYSVOL version and clients pick the change up.
* **The ADMX engine.** The console renders each setting as the Group Policy
  Management Editor does, from the domain's **central store**
  (`\\<domain>\SYSVOL\<domain>\Policies\PolicyDefinitions`: `.admx` and the
  language folders' `.adml`), falling back to the controller's own
  `%SystemRoot%\PolicyDefinitions` when no central store exists. EasyRMM
  reads these files and never writes them (adding a third party's template
  to the central store is a copy into SYSVOL that EasyRMM does not do;
  the console says "place the template in the central store", and the
  open question below asks whether to build a supported way). A Go engine,
  `server/internal/admx` (also compiled for Windows in CI), parses the
  categories, policies, `supportedOn`, `parentCategory`, `using` namespaces
  and the elements (`decimal`, `longDecimal`, `text`, `boolean`, `enum`,
  `list`, `multiText`) with their `enabledValue`, `disabledValue`,
  `enabledList` and `disabledList`, and the `.adml` strings and
  presentation. It turns a console choice (Enabled with these values,
  Disabled, Not Configured) into the exact list of `Set-` and `Remove-`
  calls. Third-party templates therefore appear by themselves, with no
  release of ours. The parsed catalogue is cached per domain, keyed by a hash
  of the files, and rebuilt when the hash changes.
* **`Registry.pol` is read, never written, by us.** A small reader of the
  `.pol` format (documented in Microsoft's open specification MS-GPREG) is
  used by the engine to compute the "current state" and the diff, from a
  backup copy (section 4) rather than from the live SYSVOL folder. The
  cmdlets are the only writers.
* **Search** across all settings (name, explanation, registry path), filter
  by "configured only", and a link from every setting to its explanation.
  Settings the ADMX cannot explain (a registry value set in a GPO that no
  template describes) are shown in an "extra registry settings" list with
  the raw key, name, type and value, editable through the same cmdlets.

### 4. Everything else: backup, edit the copy, import

For settings that are not registry-based, no cmdlet edits the content. The
supported route, the one Microsoft's Security Compliance Toolkit uses to
apply its baselines, is `Backup-GPO`, change the backup, `Import-GPO`.
GPMC itself, not EasyRMM, writes SYSVOL on import and updates the AD object,
the version numbers and the extension GUIDs.

**An edit is the following, in one `winmod` job on the chosen controller:**

1. Read the GPO with `Get-GPO` and record its `ComputerVersion` and
   `UserVersion` (each reports an AD version and a SYSVOL version).
2. `Backup-GPO -Guid <id> -Path <staging>`, where `<staging>` is a new,
   empty, per-job folder under the agent's protected work folder (ADR-0070),
   removed at the end whatever happens. This backup is also kept as the
   automatic backup of section 7.
3. Change the **copy** in the backup's `DomainSysvol\GPO\...` tree, by the
   typed editor for that area (below), never by free text.
4. Read the GPO again. **If either version differs from step 1, stop**
   (optimistic concurrency): someone changed the GPO meanwhile, and the
   console shows "changed by someone else, reload". Nothing has been written.
5. `Import-GPO -BackupId <id> -Path <staging> -TargetGuid <id>` into the
   same GPO.
6. Read the GPO again and compare with the "before" read: links,
   permissions, security filtering, WMI filter, status flags and
   description must be as before, and the report must show the intended
   change. A mismatch is reported, and the console offers the one-click
   restore of the automatic backup.

**What `Import-GPO` preserves and replaces** (from its page and the
GPMC documentation; the first check on the test domain confirms each line):

* **Replaced**: the GPO's settings, that is, everything in the backup's
  extension data: all Administrative Templates and preferences in the GPO,
  Security Settings, scripts, firewall, folder redirection, AppLocker, and so
  on. This is why step 2 backs up the whole GPO and the editor changes only
  its own area: the rest comes back as it was.
* **Not replaced**: the GPO's links and, per the GPMC documentation, its
  security filtering and delegation (the page says a migration table maps
  security principals; a plain import into the same domain needs none).
  Whether the WMI filter link and the status flags are kept is **not
  stated** on the pages read; step 6 checks and puts them back.
* **Not copied**: the DACL on Software Installation package objects (only
  with an explicit option on copy), and a script's file unless it lives in
  the GPO.
* **Version numbers**: `Import-GPO` returns the GPO with new version
  numbers (the page's examples show them rising). We rely on that and verify
  AD equals SYSVOL after.

**Typed editors in this path** (each its own slice, section *Slices*):

* **Security Settings**: `GptTmpl.inf` (account policies, local policies, user
  rights, restricted groups, services, registry and file system permissions)
  and `audit.csv` (advanced audit policy), parsed and written by a small
  INF and CSV engine of ours, round-trip tested (section 9).
* **Scripts**: startup, shutdown, logon, logoff (`scripts.ini`, `psscripts.ini`
  and the script files in the GPO's script folders), edited as an ordered
  list with parameters. A script body is stored in the copy and shown in the
  diff in full for review.
* **Windows Firewall with Advanced Security**: rules, profiles, connection
  security rules. *Decided in review:* the firewall is changed through
  Microsoft's documented NetSecurity GPO session, `Open-NetGPO`,
  `New-NetFirewallRule`/`Set-NetFirewallRule` with `-GPOSession`, then
  `Save-NetGPO` (the pages say a session loads the GPO once and saves it
  once, and name a GPO as `<domain>\<GPO name>`), because it is a documented
  editing API and needs no import. The backup-and-import route is the
  fallback if the session route fails the test-domain check. The same
  version check as step 4 applies, around the session.
* **Group Policy Preferences**: the preferences XML files (Drive Maps,
  Printers, Files, Folders, Ini Files, Environment, Shortcuts, Network Shares,
  Scheduled Tasks, Services, Local Users and Groups, Data Sources, Power,
  Regional, Start Menu, Internet, Folder Options, Devices), with **item-level
  targeting** (the filter tree), from Microsoft's open specification for the
  preferences extension (MS-GPPREF). Registry preference items with no
  targeting use `Set-GPPrefRegistryValue`; the rest use this path.
  **Credentials are never written**: the editor has no password field.
  Preferences once stored a `cpassword` that any domain user can decrypt
  (Microsoft security bulletin MS14-025); a GPO that holds one is flagged on
  the read-only view as a finding, and the editor refuses to save an item
  that carries one.
* **Folder redirection** (`fdeploy.ini`) and **AppLocker** (the policy XML),
  edited as typed forms with the product's own validation (AppLocker's
  rule collections; folder redirection's paths) and nothing free-form.

### 5. What no supported API can write: read-only in EasyRMM

The owner asked for "full". The honest answer is: **everything a supported
API can write, and nothing else**. The following have no supported write
API: the cmdlets above cover none of them, GPMC's COM model exposes them only
as opaque data, and the only way to change them is a hand edit of the AD
object or the files, which is what the owner ruled out. EasyRMM shows them
(from the report) and **does not edit them**:

* **Software Installation** (Computer and User). The package list lives as
  objects in the AD container of the GPO and as `.aas` advertise scripts in
  SYSVOL. No cmdlet or interface in the lists above creates or edits a
  package. The GPMC import carries the existing packages (and does not copy
  their DACL), so a GPO that has them is **safe to edit in other areas**:
  step 6 confirms the packages survive. Showing them is the report's job.
* **Wired Network (IEEE 802.3) and Wireless Network (IEEE 802.11) policies**,
  including 802.1X. Microsoft documents them as extensions edited in the
  Group Policy Management Editor; no cmdlet writes them. Shown read-only.
  (Where wireless profiles must be set, the console says "deploy with a
  device job", which is a different feature.)
* **IP Security policies** (the older IPsec policy, under Windows Settings,
  Security Settings). The GPO stores only a pointer to a policy object in
  AD's IP Security container, which is outside the GPO. Shown read-only, with
  the pointed-to policy's name; the newer connection security rules are in the
  firewall editor and are editable.

**Each is verified, not assumed.** Slice 6 first checks on the test domain, for
each item here and for the rest of the long tail (Public Key policies,
Network List Manager, QoS, Name Resolution Policy, Remote Installation,
Offline Files and other items the report lists), whether an import round-trip
keeps it and whether any supported API writes it. An item moves out of
read-only only if a **documented** API writes it. The console marks every
read-only area with the words "Read-only here: no supported API changes this.
Use the Group Policy Management Console." The writer found no Microsoft page
that lists every area a GPMC backup does not carry; the one known gap
reported in public sources (IP security policies and WMI filters live outside
the GPO) is handled as above and confirmed on the test domain.

### 6. The local policy editor (computers outside a domain)

A device-side `winmod` action set that runs on any Windows device the
organization has enabled, not only controllers, and is **offered by default
only on a device that is not joined to a domain** (a domain's GPO would
override it; the page on a joined device is a read-only view with the
precedence explained).

* **Registry-based settings** (Administrative Templates, user and computer
  parts): `IGroupPolicyObject.OpenLocalMachineGPO` ("opens the default GPO
  for the computer"), `GetRegistryKey`, `Save`, which refreshes policy when
  the part is enabled or disabled. The same ADMX engine renders them, from
  the device's own `%SystemRoot%\PolicyDefinitions` (the central store does
  not exist off-domain). The device's ADMX files are read by the agent and
  sent as a catalogue.
* **Security Settings**: Microsoft's `secedit`: `secedit /export /cfg` for the
  current state, and `secedit /configure /db <db> /cfg <inf> /areas <areas>`
  with an INF built by our INF engine. This changes the local security
  database, not a policy file, so the change shows in the local policy tools
  but not as a GPO; the console says so. Each configure is preceded by an
  export kept as the backup.
* **Not offered**: the local GPOs for Administrators, for non-Administrators
  and for one user (`OpenLocalMachineGPO` opens the computer-wide one only);
  the console says so.
* The same safety as section 7, less the approval step (a single computer is
  the blast radius): backup before, diff, step-up, reason, audit.

### 7. Safety

* **Automatic backup before every change, with one-click restore.** Before
  any write (and before a restore), `Backup-GPO` of the GPO is taken and the
  backup folder is compressed and **kept on the server** (the controller may
  be the thing that failed), in a `gpo_backups` table with the GPO's id and
  name at the time, the versions, the job and the actor. Size cap per backup
  20 MB (refused above, the change is not made). Retention follows
  ADR-0073's retention rules per kind: **default the newest 20 per GPO and
  anything younger than 90 days, whichever is more**, a number to confirm;
  the console never deletes the last backup of a GPO that still exists.
  **Restore** is `Restore-GPO` into the same GPO (or `Import-GPO` into a
  chosen one), is itself a change (backup first, step-up, reason, audit), and
  appears beside every change in the history.
* **A diff before saving.** The console shows the settings before and after as
  a readable diff (setting names and values from the ADMX engine; for
  non-registry areas, the parsed items, never raw files) and the full text of
  any script. Saving is a second click on the diff.
* **"Computers and users affected."** For a change, the console computes,
  read-only, the OUs the GPO is linked to (`Get-GPInheritance` and the
  GPO's link list), the computers and users in those OUs and below
  (through ADR-0075's bounded, paged reads), after security filtering, and
  shows a count and a sample, with the OUs. Modeling (`IGPMRSOP` planning
  mode) is run for a chosen sample user and computer to show whether the GPO
  would apply. The count is **an estimate**: WMI filters and item-level
  targeting are evaluated only on the client, and loopback processing
  changes user scope; the console says "up to" and lists what it could not
  evaluate.
* **Step-up, a reason, and an audit record.** Every `gpo.edit`, `gpo.link`
  and `gpo.manage` action needs step-up (ADR-0055: a second factor within 5
  minutes) and a typed reason (required, 10 to 500 characters). The audit
  row `winmod.group_policy.<action>` carries the actor, the domain, the GPO's
  id and name, the reason, the versions before and after, the backup's id and
  the **diff** (capped at 64 KiB, with a hash of the full diff and a marker
  when cut; script bodies are included in full up to the cap, and nothing
  the editor treats as a credential is ever in it).
* **Two-person approval.** Optional per organization, **required by default
  for** a GPO **linked at the domain root, linked to the Domain Controllers
  OU, or linked to a site**, and for the two Default policies. The first
  person prepares the change and its diff and submits it (a
  `gpo_change_requests` row: the staged change, the versions it was read at,
  the diff, the reason, the requester). A second person, who must hold
  `gpo.edit`, must be a different user and must pass step-up, reads the diff
  and approves or rejects, with a reason. A request expires after 24 hours
  (default). On approval the job runs the version check of section 4 and
  **refuses if the GPO changed since the request was read**. Turning the
  requirement off for an organization is audited and needs an Organization
  Administrator; a link to the domain root or the Domain Controllers OU
  stays two-person unless that setting is off. An organization with one
  administrator cannot approve its own change; the console says who can.
* **The Default policies.** The Default Domain Policy
  (`{31B2F340-016D-11D2-945F-00C04FB984F9}`) and Default Domain Controllers
  Policy (`{6AC1786C-016F-11D2-945F-00C04FB984F9}`), whose identifiers are
  fixed by Microsoft, need an **extra confirmation** (the policy's name typed
  in full, plus a warning about what each carries: password and lockout
  policy; controller rights and audit policy) and always the two-person
  rule. The scripts refuse to delete, unlink or disable them under any
  confirmation; renaming is refused too. Tests never touch them (section 9).
* **`devscope.Allowed(orgID)`** is checked by `modules.Allowed` (ADR-0073)
  before every automatic behaviour: the hourly read, the ADMX catalogue
  rebuild, the pending-request expiry, and the alert evaluation. A manual
  action by a permitted person on an organization that is not allowed still
  passes through the guard the same way every other module's does.
* **Not lock-out proof.** The guard that ADR-0075 runs by SID cannot see
  what a GPO does. The editor therefore also warns on the settings known to
  lock people out: the **deny log on** rights, **account lockout** and
  **password** policy, **Restricted Groups** that replace membership, the
  firewall's profile defaults to block with no allow rule for the agent's
  connection, and a security filtering change that removes Authenticated
  Users without leaving Read for the computers (the cause of the well-known
  "GPO stopped applying" since MS16-072). These are warnings, not refusals,
  except the last, which is refused when it would leave no principal that can
  read the GPO.

### 8. Permissions and where it lives

* **`gpo.view`**: read GPOs, the report, links, backups' metadata and
  history. **`gpo.edit`**: change the content of a GPO (settings, scripts,
  firewall, preferences) and request or approve a change. **`gpo.link`**:
  add, remove, reorder or change a link, and block inheritance (a link at
  the domain root affects every computer, so it is separate from editing).
  **`gpo.manage`**: create, copy, rename, delete, change delegation, security
  filtering, WMI filters and status, back up and restore.
* *Decided in review*: **Read-Only** none; **Technician** `gpo.view` only;
  **Site Administrator** `gpo.view`; **Organization Administrator** all four;
  **Super Administrator** all. A Group Policy change reaches the whole
  domain, as ADR-0073 says of AD, so every write needs Organization
  Administrator, and `gpo.edit` of the second person for approval means a
  second Organization Administrator. The permissions are added to
  `AllPermissions` and the unions in `rbac.go` by the same small additive
  edit as ADR-0073's.
* **A role**: ADR-0073's detection reports `ad_ds` for a controller. This
  ADR adds `gpmc` to `roles`: the GroupPolicy module is present and the
  device can reach a controller. The module is offered on a controller, or
  on a member server with `gpmc` that the organization has chosen as the
  management host (same toggle, same site override). A domain with no
  qualified host has no module. The controller for writes is chosen by
  ADR-0075 section 3's rule; a member server with GPMC runs the cmdlets with
  `-Server` set to that controller.
* **The page** (ADR-0072): a "Group Policy" view in the domain controller's
  "Roles" tab, with a card on the organization Overview (GPO count, unlinked
  GPOs, GPOs with no settings, pending approvals) and the pending approvals
  shown where the organization's other alerts are. It adds no top-level
  section and no tab. The editor opens as a full page from the view, with
  the tree of settings on the left (Computer, User; categories as in the
  Group Policy Management Editor) and the search and diff on the right.
* **Alerts**: no new alert kind in this ADR. *Decided in review*: GPO changes
  made outside EasyRMM are not detected by it (the directory's own audit is the
  source), and the card says so.

### 9. Testing, and the owner's permission

The owner allowed GPO writes on the test domain, **only in a test OU** that
EasyRMM's tests create and link to.

* **The test OU.** Every real-domain test creates its own OU under a fixed,
  disposable parent, creates its GPOs from scratch, links them to that OU
  **and nowhere else**, and removes the links, the GPOs and the OU at the
  end, including on failure. The scripts the tests call refuse any link whose
  target is outside the test OU (a guard in the test harness, separate from
  the product's). **The Default policies are never edited in a test**, nor
  linked, nor unlinked, nor modeled against, and no test touches the domain
  root, the Domain Controllers OU or any site.
* **Without a domain, in CI, on Windows runners**: the ADMX engine against the
  real Windows ADMX set (every policy parses; every element type renders and
  produces the right calls), and the **`Registry.pol` round-trip**: a
  `.pol` written by Microsoft's own cmdlets (a local GPO, via the
  `IGroupPolicyObject` route) read back by our reader, and a table of edits
  compared by value. Also the INF, CSV and preferences XML round-trips (our
  engine parses and writes a file that GPMC then accepts, using a local
  backup import where possible), the script AST check for the new catalogue,
  hostile-value fixtures, and the diff and approval logic against the real
  PostgreSQL.
* **On the test domain**, per slice: each action run once, its effect read
  back through the report, the AD and SYSVOL versions compared, a client
  (an enrolled device in the test OU) refreshed with `Invoke-GPUpdate` and
  `gpresult` checked, the automatic backup restored and the result compared,
  and a deliberate concurrent change from another session to prove the
  version check refuses. The first run answers the open facts above: SYSTEM
  versus a credential, what import keeps (WMI filter, status), whether a
  hand-edited backup imports, whether `Open-NetGPO` works as SYSTEM, and the
  exact members of the COM model.
* No test claims a result it did not run; a check not run is listed in the
  slice's report.

## Slices

1. **Management and the read-only "every setting" view.** The role, toggle and
   permissions; the first real-controller run (identity, COM members);
   list, create, copy, rename, delete; links and inheritance; security
   filtering, delegation, WMI filters, status; backup, restore and the
   automatic backup table and retention; reports parsed into the tree;
   step-up, reason, audit; the Default-policy guard; two-person approval; the
   page and the card.
2. **Administrative Templates editing.** The ADMX engine and its catalogue,
   the `Registry.pol` reader, the editor with search, the diff, "computers
   and users affected" and modeling, registry preferences; the CI round-trip.
3. **Security Settings and scripts.** `GptTmpl.inf`, `audit.csv`, scripts;
   the backup-edit-import path with the version check; the first proof that
   a hand-edited backup imports.
4. **Firewall.** Rules and profiles through the GPO session, import fallback.
5. **Preferences.** The preferences XML and item-level targeting; folder
   redirection and AppLocker may move here if slice 3 leaves them.
6. **The long tail.** The check of section 5 for every other area the report
   lists; each is made editable only when a documented API writes it, else
   it is recorded read-only.
7. **The local policy editor.** Section 6.

Slice 1 depends on ADR-0073's framework slices and ADR-0075's controller
choice. Slice 2 needs 1. Slices 3 to 6 need 1 and the diff of 2. Slice 7
needs the ADMX engine of 2 and nothing else.

## Consequences

* The console can do, through Microsoft's own APIs, most of what the Group
  Policy Management Console does, and shows the rest read-only. "Full" is
  stated as what a supported API can write, with the gaps named.
* A GPO change is a heavy action: backup, diff, approval for the sensitive
  ones, a version check. It is slower than the GPMC and the owner should
  expect that; each step is a protection.
* The server stores GPO backups; they can hold scripts and settings an
  organization treats as private. They are kept with the same access as
  `gpo.view` plus `gpo.manage` to download, and fall under the retention above.
* The ADMX engine, the INF and preferences engines and the `.pol` reader are
  new code with no Microsoft dependency at run time, and need the CI
  round-trips to stay honest as Microsoft's templates change.
* The version check is a check, not a lock: another administrator saving in
  the GPMC in the seconds between the second read and the import can still
  be overwritten for the non-registry areas. Registry-based edits do not have
  this window (each is a single Microsoft API call). The step-6 comparison and
  the automatic backup are the net.

## Risks

* **SYSTEM cannot write.** The fallback is the per-request credential; if an
  organization will not type one, the module is read-only for it.
* **A hand-edited backup is rejected or mis-imported.** Not verified. Slice 3
  proves it first; if it fails, the non-registry areas become read-only and
  slices 3 to 5 shrink to what other APIs allow (the firewall session stands
  alone).
* **Import changes what it should not** (the WMI filter, status flags, a
  Software Installation package). Step 6 checks and restores; a failure
  there blocks the slice.
* **Microsoft changes the format** of a file we edit. The CI round-trip on
  the newest Windows Server runner is the alarm; the editor for that area is
  turned off by a server flag until fixed.
* **A bad GPO change locks out a domain.** The warnings and approval reduce it;
  they cannot remove it. The one-click restore is the recovery, and it needs a
  working path to the controller, which a firewall change can cut. The
  firewall editor therefore refuses a profile change that would block the
  agent's own connection, and the tests include a deliberate failure.
* **Scale**: a domain with thousands of GPOs or a very large Registry.pol.
  Reads page; a GPO whose backup exceeds the cap is read-only.
* **The COM model** (`gpmgmt.dll`) is documented as legacy. It is the only
  route for WMI filters and status; if a later Windows drops it, those actions
  become read-only.

## Open questions, with defaults

1. **Retention** of automatic backups: default the newest 20 per GPO and 90
   days, whichever is more. (No separate retention ADR was found; ADR-0073's
   per-kind retention is the carrier.)
2. **Approval expiry**: default 24 hours.
3. **Approval for a single-administrator organization**: default none possible
   and the setting must be turned off, audited, by an Organization
   Administrator.
4. **Third-party ADMX upload**: default none (the console says to put the
   template in the central store). A supported way would be a Microsoft API
   that does not exist in the lists above; the question is whether to build
   a documented file copy anyway. The default keeps the owner's ruling.
5. **Who may download a backup**: default `gpo.manage`.
6. **Domain-joined local editing**: default read-only; a switch for a
   "break-glass" local edit is not built.
7. **Local GPOs for Administrators and users**: default not offered.
8. **Modeling** for a sample: default one user and one computer chosen by the
   operator; a bulk model is later.
9. **Whether a Group Policy alert** for changes made outside EasyRMM is wanted
   (from ADR-0060's event collection): default no.

## Slice 1 amendments (built 2026-11-26)

Each is *Amended 2026-11-26 (decided in review)*: the code proved the plan wrong, and the safe thing was done.

1. **Backups travel inside a result, so they are small.** A result line is at most 64 KiB and a job's parameters at most 16 KiB
   (`agentproto.MaxParamsBytes`), so the 20 MB cap of section 7 cannot hold. A backup is the zip of `Backup-GPO`'s folder in
   base64 inside the change's result: at most **36,000 bytes zipped**. A GPO whose backup is larger stops the change
   (`backup_too_large`, nothing is written) and is changed in the GPMC. The server moves the zip out of the result into
   `gpo_backups` (the stored result holds none). A restore sends the backup back **in chunks of 12,000 base64 characters**:
   `gpo_restore_stage` writes each into the agent's protected folder under ProgramData, then `gpo_restore` joins them, checks
   the SHA-256 the server keeps, extracts and runs `Restore-GPO`. The server accepts a restore only of a backup it holds, for
   that GPO and organization, by hash. A channel for larger backups (a chunked upload from the agent) is follow-up work and
   the owner should decide whether it is wanted.
2. **No per-request credential.** The GroupPolicy cmdlets take no `-Credential`, so section 1's fallback cannot be built the way
   ADR-0075 does it. If SYSTEM on the controller may not write, the module is read-only until another way (a run-as) is
   decided. The first real-controller step still answers the question.
3. **Status and description are set on the `Gpo` object**, not through COM: `Get-GPO` returns a `Gpo` whose `GpoStatus` is
   settable. COM (`GPMgmt.GPM`) is used only for WMI filters, where the module has no cmdlet.
4. **The audit's diff is capped at 12 KiB**, not 64 KiB: the audit's own limit on a row's details is 16 KiB. A hash of the whole
   diff and a `diffCut` marker say when it was cut. Slice 1 has no content editor, so the diff is the change's before and
   after (`name`, `status`, `target`, ...); the settings diff comes with slice 2.
5. **Approval covers more than the ADR lists, and one thing less.** The gate (server, before a job exists) refuses without an
   approval: a change to a Default policy, a link, unlink, order, enabled, enforced or inheritance block at the domain root, the
   Domain Controllers OU or a site (judged from the target's distinguished name), and a content change to a GPO that the
   console last read as linked at one of those (from the stored `gpo_get` result). The gate **fails closed**
   (*Amended 2026-11-26, decided in review*): a GPO with no readable `gpo_get` record on that controller counts as linked at a
   sensitive place, so an API caller cannot skip the rule by never reading. The console reads a GPO before it offers any change.
   An organization can require approval for everything. An approval is used once, within an hour, for exactly the stored
   parameters. A request lapses after 24 hours and is closed when it is next read (no background job). Creating a GPO is held
   only when the organization requires approval for everything.
6. **The role is `gpmc` on a domain controller only.** A member server with GPMC as the chosen management host is not offered in
   slice 1. The module is offered where the agent reports `gpmc`: a running NTDS, the controller product type, and the
   GroupPolicy module installed.
7. **The "affected computers" count, modeling and the settings diff are slice 2's** (section *Slices*), as is RSoP; slice 1 has
   none of them. Delegation is shown, not changed (security filtering is changed); changing delegation is a later slice.
8. **Unverified on a real controller** (the first run of the owner's smoke test): every script. They pass the AST check and run
   to `module_missing` on a machine without the module; their calls were written from Microsoft's pages for each cmdlet and
   the GPMC COM members (`GetDomain`, `SearchWmiFilters`, `GetGPO`, `SetWmiFilter`), and the sample outputs in the tests are
   written by hand, not captured.

## Slice 2 amendments (registry editor built 2026-12-03)

Each is *Amended 2026-12-03 (decided in review)*.

1. **The registry editor comes first, the ADMX engine second.** Slice 2 is built in parts. The first part is the editor of
   section 3's "extra registry settings": the values under a key, by key, name, type and value, with no template. It needs no
   new engine and no transfer of Microsoft's template files. It makes `group_policy.reg_list`, `reg_set`, `reg_remove`,
   `pref_set` and `pref_remove`. They run the way slice 1's changes do: a backup first, the versions the page read the GPO at,
   a typed reason, a step-up, the Default-policy name, the approval gate and an audit row with the before and after.
2. **Policy and preference are two actions each, and nothing else is offered.** A policy is `Set-GPRegistryValue` (or
   `-Disable`, which writes the "delete this value" marker) and `Remove-GPRegistryValue`. A preference is
   `Set-GPPrefRegistryValue` (action Create, Replace, Update or Delete) and `Remove-GPPrefRegistryValue`. `-Additive` and
   removing a whole key are not offered: a key is only listed, and a value is removed by name.
3. **The current state is read with `Get-GPRegistryValue`, not from `Registry.pol`.** Section 3 plans a reader of the `.pol`
   format over a backup copy. The editor does not need it: the cmdlet reports each value, its type and its state, and the report
   already shows every setting. A `.pol` reader would be code nothing calls until the ADMX engine needs the "current state" of
   a policy, so it is built with that engine.
4. **A parameter cannot hold a line break**, so a multi-string value travels as its items joined by `|`, and an item cannot
   hold `|`. Binary values travel as hexadecimal text.
5. **Keys are bounded.** A key starts with `HKLM\` for a computer setting and `HKCU\` for a user setting, is at most 16 levels
   deep and 1000 characters, and holds none of `/ < > | " * ? :`. A value name holds none of `\ / < > | " * ?`. The server
   checks both before a job exists.
6. **Not run on a real domain.** Every script is unproven on a controller: the cast of a DWord and a QWord, what
   `Get-GPRegistryValue` returns for a missing key (the script reads "file not found" and "path not found" as empty and
   anything else as a failure), and whether `-Disable` takes a value name all wait for the first run on a test domain. The
   sample outputs in the tests are written by hand.

## Slice 2 amendments, part 2 (ADMX engine built 2026-12-03)

Each is *Amended 2026-12-03 (decided in review)*.

7. **The templates reach the server by a chunked, console-driven copy of the controller's folder.** A result is at most 64 KiB and a
   job's parameters 16 KiB, and the controller's `PolicyDefinitions` is about 7 MB (224 ADMX files and 224 en-US ADML files on Windows
   Server 2025, one of them 1.7 MB). `group_policy.admx_manifest` lists the files (path, size, SHA-256, 150 to a page, ADMX at the top
   and one language's ADML), and `group_policy.admx_fetch` returns the next files gzip-compressed in base64, at most 44,000
   characters a result; a file that does not fit comes in parts (`offset`). The whole of 7 MB is about 1.2 MB compressed (the real
   output is in `testdata/sample/admx_fetch_*`). The console loops: list, then ask the server what it still needs
   (`GET .../gpo/admx/status`) and fetch that, until the server holds every file. The server keeps a file once, by hash, per
   organization (`gpo_admx_files`), so a refresh fetches only what changed. A file is stored only if it unzips to its stated hash, and
   at most 4 MiB. The source is the domain's central store when the controller can read it, else its own folder. The files are only read.
8. **`Registry.pol` is read from `Backup-GPO`, in `group_policy.pol_read`.** The script backs the GPO up into the agent's protected
   staging folder (Microsoft's command, the same one the automatic backup uses), reads `Machine\registry.pol` and `User\registry.pol`
   from the copy, deletes the folder, and returns each file gzip-compressed (at most 24,000 characters; a larger file is reported as
   too large and the page shows no state). The server parses it (`server/internal/admx`, MS-GPREG). The state of every setting, the
   list of configured settings, the extra registry settings and the diff come from it. A change to a GPO drops its stored read.
9. **A setting is changed by one job, `group_policy.policy_apply`.** The server turns the console's choice (Not configured, Enabled with
   element values, Disabled) into a list of registry operations from the template's rules (`enabledValue`, `disabledValue`, the
   lists, each element type; Disabled writes the "delete" marker with `Set-GPRegistryValue -Disable`, a list is replaced by removing
   its key first unless the template says `additive`), at most 200 of them, and the job runs them under one backup and one version
   check, with the same gates as `reg_set`. The operations are validated by the server again before the job exists. The
   operation list is shown to the person before they confirm.
10. **The settings diff compares registry policy only,** a stored backup with the GPO as last read, or two backups (`GET
    .../gpo/diff`), with each value named by its template. Other areas (security settings, scripts) come with their own slices.
11. **Affected counts** (`group_policy.gpo_affected`): the enabled computers and users under each container the GPO is linked to, each
    counted once, with who has Apply and the WMI filter named. They are the most the GPO can reach: security filtering by group and
    the WMI filter narrow them and are shown, not applied. Computers in a site are not counted.
12. **Modeling is built, Resultant Set of Policy for a real computer is not.** `group_policy.modeling` runs Group Policy Modeling through
    the GPMC object model for a computer and a user placed in containers and lists which GPOs would apply. RSoP of a real computer
    (`Get-GPResultantSetOfPolicy -Computer`) asks a computer the controller must reach by a name taken from a request, which the
    module rule of ADR-0076 forbids a script (the AST check refuses `-Computer` from a parameter). *Built in amendment 37:* the script runs on the computer itself, so no
    name is taken from a request.
13. **Proven where.** The real `admx_manifest` and `admx_fetch` scripts ran, unchanged, in Windows PowerShell 5.1 on the owner's
    domain controller `ad-certserver` (read-only: they list and read files in `C:\Windows\PolicyDefinitions`), including a file in two
    parts; their outputs are the tests' samples. The engine parses synthetic template files written for the tests (the same parser features, no copy of a Microsoft file: amendment 39)
    and the server tests run the whole transfer through PostgreSQL on outputs of the same shape. Not run on a domain controller: `pol_read`,
    `policy_apply`, `gpo_affected` and `modeling` (the first needs `Backup-GPO`, the second changes a GPO; the others were tried and
    the directory walk shared with slice 1 failed in the remote session, which is not the agent's SYSTEM context). Open facts for the
    first run on a test domain: that `Set-GPRegistryValue -Disable` with no value name writes the "delete all values" marker, and
    that `Remove-GPRegistryValue` of a key removes its values.

## Slice 3 amendments (Security Settings, audit policy and scripts built 2026-12-03)

Each is *Amended 2026-12-03 (decided in review)*.

14. **One generic path, typed editors on the server.** The typed logic (the INF, CSV and script-list files) is Go in `server/internal/secedit`,
    where it is tested; the controller only reads and replaces files. `group_policy.backup_read` makes a working copy with `Backup-GPO`
    in the agent's staging folder, returns the files of one area (`security`: `GptTmpl.inf`; `audit`: `audit.csv`; `scripts`:
    `scripts.ini`, `psscripts.ini` and the script files, at most 40 a folder, 48 KiB each), gzip in base64, and deletes the copy. The server
    builds the typed model from the stored read. A change is planned by the server (`POST .../gpo/edit/plan`): it applies the typed
    operations to the files it read, builds one zip of the files that change with a manifest (path, the SHA-256 the file had when it was read,
    delete flag) and keeps it in `gpo_edit_plans` with its diff. The zip travels to the controller in up to six pieces
    (`edit_stage`, 12,000 characters each), the way a restore does.
15. **`group_policy.backup_edit` is the ADR's section 4 sequence, with two additions.** It reads the GPO and its versions, checks the
    zip against the hash the plan kept, takes the automatic backup (kept on the server), makes a second working copy, checks each file is
    still the one the server read (its hash), replaces the files, re-reads the GPO and stops if a version moved, runs
    `Import-GPO -BackupId -TargetGuid`, puts back the GPO status and WMI filter if the import changed them (the ADR's open question),
    takes a third copy and compares the files that landed, normalized (decoded, trimmed, comments and spacing around `=` dropped, lines
    sorted), with the files that were meant. The answer says `verified` and lists what was put back. A mismatch is not undone by the
    script; the console says so and the backup restores it. The gate refuses an `edit_stage` or `backup_edit` that names a plan the server
    did not make for this controller and GPO, and a `backup_edit` whose hash or piece count differs from the plan's, so an approval is for
    exactly the planned change. The audit row carries the plan's diff (8 KiB), `verified` and the notes.
16. **A file that did not exist is created, and the import may ignore it.** A GPO with no `GptTmpl.inf` gets a new file in Windows' own
    layout (UTF-16 with a byte order mark). Whether `Import-GPO` then registers the file with the GPO's extension data (`Backup.xml`) is
    not shown by any page read and is the first thing to check on a test domain; the read-back says so if it did not.
17. **What is typed.** Account, lockout and Kerberos policy; every user right of the common list (principals are SIDs, with well-known
    ones offered); 28 security options; restricted groups (SIDs); service startup (the permission of a service already in the file is kept,
    a new one gets Windows' usual); registry and file permissions (SDDL checked for its shape); the 60 advanced audit subcategories (the
    table is read from `auditpol /list /subcategory:*` on Windows Server 2025); startup, shutdown, logon and logoff scripts as ordered
    lists of command or PowerShell scripts, with the text of those kept in the GPO (48 KiB, shown in full in the diff). Anything else in
    a file is kept byte for byte (a test round-trips files). Folder redirection and AppLocker are not built (slice 5 may take them).
18. **Proven where.** The engine and the build of the payload are tested on files in Windows' layout; the server flow (read, model, plan,
    pieces, gate, approval binding, audit) runs against PostgreSQL with the controller's answers recorded by hand. `backup_read` and
    `backup_edit` have not run on a domain controller: `Backup-GPO` and `Import-GPO` write, and the owner's controller is read-only for
    this work. The AST check and the helper checks (path rule, comparison) pass in PowerShell 7.

## Slice 4 amendments (firewall built 2026-12-03)

Each is *Amended 2026-12-03 (decided in review)*.

19. **The firewall is read and changed through the NetSecurity GPO session only.** `group_policy.fw_list` reads a GPO's rules and its three
    profiles with `Get-NetFirewallRule`, `Get-NetFirewallPortFilter`, `Get-NetFirewallAddressFilter`, `Get-NetFirewallApplicationFilter` and
    `Get-NetFirewallProfile`, all with `-PolicyStore "<domain>\<GPO name>"`, the way the cmdlets' pages name a GPO, and joins the filters
    to their rule by instance. `fw_rule_set` (new rule, or change of one by its name), `fw_rule_remove` and `fw_profile_set` take the GPO's
    versions, make the automatic backup, `Open-NetGPO`, `New-`, `Set-` or `Remove-NetFirewallRule` or `Set-NetFirewallProfile` with
    `-GPOSession`, and `Save-NetGPO` once; the answer carries the rule's text before and after. They run through the gates of every change.
    A rule is a name, direction, action, enabled, profiles, protocol, local and remote ports (only with TCP or UDP), local and remote
    addresses and a program, each checked by a pattern before a job exists. Connection security rules, service and package filters, and
    the profile's firewall-state notification settings are not offered.
20. **The backup-and-import fallback.** *Built in amendment 35.*
21. **Proven where.** The parameter checks (patterns, the port-with-protocol rule, a profile change that changes nothing), the gates, the
    audit row and the backup are tested against PostgreSQL; the row building from the NetSecurity objects runs on stand-ins in PowerShell 7
    (92 helper checks); the AST check passes. No firewall script has run on a domain controller. Open facts for the first run: that
    `Get-NetFirewallRule -PolicyStore` reads a GPO by `<domain>\<name>` from the controller, that the filters' `InstanceID` equals the
    rule's `Name`, that `Set-NetFirewallRule` takes `-LocalPort` and the others as written, and that `Save-NetGPO` raises the GPO's version
    in the directory and SYSVOL together.

## Slice 5 amendments (Preferences built 2026-12-03)

Each is *Amended 2026-12-03 (decided in review)*.

22. **Preferences go through the same backup, edit and import path as section 4's other files.** `backup_read` has a fourth area,
    `preferences`: the XML file of each group folder under `Machine\Preferences` and `User\Preferences` (at most 40 files, 48 KiB each).
    `server/internal/gpp` reads a file into a tree that keeps every attribute and element in its place (a test round-trips a file
    byte for byte), lists its items (an element with a `uid` and a `Properties` child, in any folder collection), and changes them:
    update (name, properties set and unset, enabled or disabled, filters), remove, duplicate and move. Registry preference items with
    no targeting still use `Set-GPPrefRegistryValue` (slice 2); the others, and any item with targeting, use this path.
23. **No item kind is invented, and no file is created.** *Superseded by amendment 38: the class identifiers are now read from [MS-GPPREF] and new items and files are made.* The text below is what was decided first. An item kind has class identifiers (`clsid`) that are Microsoft's. The writer
    could not read them from a page it could verify and will not type them from memory, so a new item is a **copy of an existing one**
    (new `uid`, the original's class identifiers, then changed), and a preference file that is not in the GPO is not made: the console
    says the first item of a kind is made in the Group Policy Management Console, after which EasyRMM manages the rest. This is the
    sole narrowing of ADR section 4's list of kinds; it is recorded here, not hidden.
24. **Item-level targeting is a typed filter tree with the specification's element names** (`FilterGroup`, `FilterComputer`,
    `FilterOrgUnit`, `FilterIpRange`, `FilterSite`, `FilterOs`, `FilterRegistry`, `FilterFile`, `FilterWmi`, `FilterCollection` and the
    rest of the pattern `Filter[A-Za-z]+`), each with `bool` (AND or OR), `not` and its attributes, nested at most four deep, at most
    30 in a list. Attribute names and values are checked (a name is letters, digits and underscore; a value has no line break and at
    most 2048 characters). The console offers the common kinds with their usual attribute names and takes any attribute as a
    name and value; it does not check that a filter's attributes are the ones the kind takes.
25. **Credentials are never written.** The editor has no password field. An attribute whose name holds "password" (including
    `cpassword`) is refused in a change. An item that already carries one is shown, flagged "stored password" and is refused for
    update, copy and move; it can be removed. Its value is never sent to the console.
26. **Proven where.** The engine on a file written from the specification (not a recording), the payload build, the model, the web flow, and
    the same read-back verification as section 4 (the controller compares the file that landed). Nothing ran on a domain. Open facts:
    that a preference file edited this way is imported and applied by clients (Import-GPO copies preference files as part of the backup),
    that the line layout of a rewritten file is accepted, and the `changed` stamp's format (`yyyy-MM-dd HH:mm:ss`, UTC).

## Slice 6 amendments (the long tail, 2026-12-03)

Each is *Amended 2026-12-03 (decided in review)*.

27. **The check of section 5 is not run, and no area leaves read-only because of this slice.** Section 5 asks for a check on a test
    domain, for each area, of whether an import round trip keeps it and whether a supported API writes it. No test domain exists, and
    the owner's domain is read-only for this work, so the check could not be made. What this slice does instead is classify every
    area outside the ones the console edits, from Microsoft's documentation, and make the console say so. `LongTail` in
    `server/internal/winmod/grouppolicy/report.go` is the table; the console shows its note under the area in a GPO's settings (the
    report's extensions); an area with no note is one the console edits.
28. **Two kinds of note.** *Read-only here* (no supported API): Software Installation, wired (802.3) and wireless (802.11) network policies,
    IP security policies, Public Key policies (certificates and enrollment settings), Network List Manager, and the legacy Remote
    Installation and Internet Explorer Maintenance. *Not editable here yet* (a supported way exists and is not built): Policy-based QoS (the
    NetQos policy commands take a GPO as policy store), the Name Resolution Policy Table (the DnsClient commands take a GPO name),
    AppLocker (`Set-AppLockerPolicy` takes a GPO) and Folder Redirection (no command; it could be edited through the backup and
    import path of section 4, as `fdeploy.ini`). Each of these four is a slice of its own; none is built, because the writer could not
    verify a cmdlet's parameters or an import's behaviour against a domain, and an area moves out of read-only only after the check.
29. **What a real domain shows.** The owner's controller (read-only) has eight GPOs whose reports list only the `Registry` and `Security`
    extensions, both of which the console edits. The classification is therefore unexercised by a real report; its test runs on names.

## Slice 7 amendments (the local policy editor, 2026-12-03)

Each is *Amended 2026-12-03 (decided in review)*.

30. **Local Security Settings are built; local registry-based policy is read, not changed.** *The registry-based change is built in amendment 36.* Section 6 names `IGroupPolicyObject` and its
    COM members (`OpenLocalMachineGPO`, `GetRegistryKey`, `Save`) for registry-based local policy. That interface's member order and
    the extension identifiers `Save` takes are not on a page the writer could verify, and a wrong vtable layout in a COM call is not a
    failure that a test finds. So the console shows a computer's own administrative templates (from its own `%SystemRoot%\PolicyDefinitions`,
    through the same copy and engine as slice 2) with the state of its local `Registry.pol` files (`local_pol_read`, a read of the two
    files), and says why it does not change them. Security Settings use Microsoft's `secedit`, as section 6 says: `secedit /export /areas
    SECURITYPOLICY` to read, and `secedit /configure /db <new> /cfg <inf> /areas SECURITYPOLICY` to change.
31. **A change is an INF of only the settings to set.** The server builds it with the typed engine of slice 3 (`secedit.Apply` on a new
    file: the catalogue's account, lockout and Kerberos policy, user rights and security options), plans it against the computer's
    last export (the diff shows only keys that differ), and sends it as one parameter (gzip in base64, at most 12,000 characters) with
    its SHA-256. The job's check decodes it again and refuses any section, key or value the catalogue does not allow, so a request made
    by hand is held to the same rules. The script refuses a computer joined to a domain, exports before and after, and reports
    `verified` (every line set reads back). A setting cannot be "left Not configured": the local database has no such state, so only a
    value can be set.
32. **The backup of a local change is its record, not an export.** Section 6 asks that each configure be preceded by an export kept as the
    backup. The export is made and read, but a full export is not kept: it would sit in `gpo_backups`, whose rows are zips of a GPO that a
    restore expects. The audit row keeps the settings that were set (and `verified`); setting them back is another change. This narrows
    section 6 and is recorded here.
33. **Off-domain only by default, no approval.** The tab "Local policy" is on every Windows computer's page that is not a domain
    controller (and the viewer holds `gpo.view`); a change is offered only when the computer is not joined to a domain, and the script
    refuses otherwise. It needs `gpo.manage`, a reason and a step-up, and has no second-person step (a single computer is the blast radius).
    The template and local-policy reads need no role (`anyWindowsFor`), only a Windows computer the module is on for.
34. **Proven where.** `local_status` and `local_pol_read` ran, unchanged, in Windows PowerShell 5.1 on the owner's domain controller
    (read-only); their outputs are the tests' samples, and the second is a real `Registry.pol` that the reader of slice 2 parses (it holds
    the Edge policy keys). `local_secedit_read` and `local_secedit_apply` write (a temporary export on the computer) and were not run.
    The server flow (read, model, plan, the check at job creation, the audit row, a domain-joined computer, Read-Only, another
    organization, a computer with no role) runs against PostgreSQL. Open facts for the first run: that `secedit /configure` with a
    delta INF sets only what the INF names, and that the exported INF's layout reads back with the keys the catalogue names.

## Amendments made when slice 7 was finished (2026-12-03)

Each is *Amended 2026-12-03 (decided in review)*.

35. **The firewall by the backup-and-import route is built (the fallback of amendment 20).** A GPO keeps its firewall rules in its
    `Registry.pol`, under `Software\Policies\Microsoft\WindowsFirewall\FirewallRules`: one `REG_SZ` value per rule, the value's name the
    rule's ID and its data the rule string of Microsoft's open specification [MS-GPFAS] section 2.2.1, "Firewall Rule and the Firewall Rule
    Grammar Rule" (`v2.10|Action=Allow|Active=TRUE|Dir=In|Protocol=6|LPort=80|App=...|Name=...|`; the grammar is in its Appendix B).
    `area: firewall` of the import engine of section 4 reads those values from the backup of the GPO and changes a rule **token by token**, so a
    token this editor does not know (a service, an interface type, an authorisation list) is kept. It writes the strings the specification
    allows and refuses the rest: ports only with TCP or UDP, a keyword only where the grammar has it (`LocalSubnet`, `DNS`, `DHCP`, `WINS`,
    `DefaultGateway` for a remote address; `RPC`, `RPC-EPMap`, `Teredo`, `IPHTTPSIn` for a local port), no `|` in a text. `Registry.pol` is rebuilt with the
    entries it had, and imported with the same backup, version check and read-back as Security Settings. The console has **Rules by import** on the
    Firewall tab for a domain where saving a rule the usual way fails. Profiles (state, default actions, logging) are not in this route: they are ordinary
    registry policy values that the registry editor of slice 2 sets. Connection security rules are not offered. *Proven:* the codec and the
    refusals in tests, the plan and the model in the web flow. *Not proven:* on a domain, and that `Import-GPO` leaves an edited `Registry.pol`
    rule list as written.
36. **Local registry-based policy is changed through `IGroupPolicyObject`.** The layout of the interface's members is checked against
    Microsoft's own generated metadata of `gpedit.h` (win32metadata, as published in the `windows-rs` bindings): after `IUnknown` the order is
    `New`, `OpenDSGPO`, `OpenLocalMachineGPO`, `OpenRemoteMachineGPO`, `Save`, `Delete`, `GetName`, `GetDisplayName`, `SetDisplayName`, `GetPath`,
    `GetDSPath`, `GetFileSysPath`, `GetRegistryKey`, `GetOptions`, `SetOptions`, `GetType`, `GetMachineName`, `GetPropertySheetPages`, with the
    interface `EA502723-A23D-11d1-A7D3-0000F87571E3` and the class `EA502722-A23D-11d1-A7D3-0000F87571E3`; `GPO_OPEN_LOAD_REGISTRY` is 1, the
    user section 1 and the machine section 2. The Learn pages give the members and `Save(bMachine, bAdd, pGuidExtension, pGuid)` alphabetically, not in
    vtable order, which is why amendment 30 did not build it; the metadata does. `Save` takes the registry extension (`REGISTRY_EXTENSION_GUID`,
    `{35378EAC-683F-11D2-A89A-00C04FBBCFA2}`, the one the Learn page of `Save` says to pass for `.pol` files and [MS-GPREG] lists) and the Administrative
    Templates snap-in `{0F6B957E-509E-11D1-A7CC-0000F87571E3}`. `local_policy_apply` takes `scope`, `ops` and `setting` (the operations the template
    engine planned for the computer's own templates: the same four as a GPO's `policy_apply`), refuses a computer joined to a domain, opens the local
    policy with a fixed piece of C# (literal text, as the AST check requires), changes its registry key (`set`, `remove`, `removeKey`, and `disable` as the
    `**del.<name>` and `**delvals.` markers of [MS-GPREG]), calls `Save`, and reads the values back through a second open. It needs `gpo.manage`, a
    reason and a step-up, like the Security Settings change. *Proven:* the C# compiles; the AST check passes; the operations run on a stand-in key in
    PowerShell 7 (the 102 helper checks); the server flow against PostgreSQL. *Not proven:* on Windows. The test computer that was to take it is deleted,
    and the owner's controller must not take a local change. Open facts for the first run: that the key `GetRegistryKey` returns takes `**del.` markers as
    values, and that `Save` writes them to `Registry.pol` unchanged.
37. **Resultant Set of Policy for a real computer is built without a name from a request** (amendment 12 asked how). ADR-0076 forbids a request
    value reaching a parameter that names another machine. `group_policy.rsop_read` therefore names none: it runs `gpresult.exe /scope computer /x
    <file> /f` on the computer it is sent to, takes no parameter at all, and summarises the XML on that computer (the GPOs with link, applied order,
    and why one did not apply: unreadable, denied, a filter, a disabled link; the scopes searched; how each client-side extension ran; the administrative
    template settings that took effect with the GPO that won each). The target is a device the caller may use the module on, and the job runs on that
    device's own agent, so the "name" is the device record the server already checks. The user scope is not read: it needs a signed-in user's session,
    which a service does not have. *Proven:* the script ran under strict mode on the owner's controller (read-only; gpresult wrote one temporary file,
    removed at once; nothing in the directory, DNS, the CA or any GPO was touched) and its output is the test's sample; the AST check passes.
38. **New preference items and files are made, with class identifiers from [MS-GPPREF].** Amendment 23 refused to type class identifiers it could not
    verify. They are now copied from section 2.2.1.1.2, "Outer and Inner Element Names and CLSIDs", and the file paths from section 2.2.1, "Preferences
    Policy Message Syntax" (`Drives\Drives.xml`, `Groups\Groups.xml` and the rest), and the common attributes from section 2.2.1.1.3. `gpp.Kinds` holds the
    table for Drive Maps, Printers, Files, Folders, Environment Variables, Ini Files, Shortcuts, Network Shares, Services, Local Users and Groups, Data
    Sources, Devices, Registry and Applications; a test pins several against the specification. An `add` operation makes an item (the item's `clsid`, a
    new `uid`, the properties given as attributes, targeting), and `create` names the type when the GPO has no file of it, which is then made with the
    outer element and its `clsid`. The types whose items hold nested XML (Scheduled Tasks, Folder Options, Power Options, Internet Settings, Network
    Options, Start Menu, Regional Options, Control Panel) are not offered. Drive Maps are for users only, as [MS-GPPREF] says. The editor does not check
    which attributes a kind takes. Credentials are still never written. *Not proven:* that a GPO whose preference file is made by an import is processed by
    clients: that needs `Import-GPO` to register the preference extension in the GPO's extension list. If it does not, opening and saving the GPO once in
    the Group Policy Management Console does.
39. **Two findings on the owner's controller, read-only (2026-12-03).** (a) `gpo_affected` failed in `Get-LinkTargets`: `Forest.Sites` is `$null` on a WinRM
    NTLM (network) logon and a serverless LDAP bind to the configuration partition fails with "An operations error occurred"; and `IGPMDomain.GetSOM` refuses
    a site path ("Value does not fall within the expected range"). Sites are now listed by an LDAP search of `CN=Sites,<configuration>` on the named controller,
    and a site's scope of management is opened through the GPMC sites container (`GetSitesContainer`, `GetSite`). The fixed script lists the nine link targets of that
    domain and reads the site's links. (b) The test fixtures held copies of three of Microsoft's template files and the recorded fetch outputs held copies of six. They are
    replaced by synthetic ADMX and ADML files written for the tests (the same features: a shared base file with categories and `supportedOn` definitions, `using`
    prefixes, enums with number and text values, decimals with limits, text boxes, presentations, class Both), and the fetch outputs are built from them; the
    listing page `admx_manifest_page0.txt` holds only names, sizes and hashes.

## Amendments made in the final wave (2026-12-04)

Each is *Amended 2026-12-04 (decided in review)*. Amendment 44 records the run on the test domain and corrects what the earlier ones say where it found them wrong.

40. **The preference types with nested XML are handled, with the formats of [MS-GPPREF].** Amendment 38 left out Scheduled Tasks, Folder Options, Power Options,
    Internet Settings, Network Options, Start Menu and Regional Options. They are now in `gpp.Kinds` with the outer and inner element names and class
    identifiers of section 2.2.1.1.2, the paths of section 2.2.1 and the elements of the examples in section 4. Most keep their settings as attributes of `Properties`;
    Scheduled Tasks keep `<Triggers>` inside it and a TaskV2 a whole Task Scheduler document; Internet Settings keep their values as elements. `gpp.XML` (`nested.go`) carries those elements
    in and out: checked for element and attribute names, size (400 elements, 10 deep, 4,096 characters of text), no password in a name or an attribute, and text or children but not both.
    `PrefOp` has `nested` (on `add`, and on `update` where it replaces the tree) and `itemAttrs` (`image`, `desc`, `userContext`, `removePolicy`, `bypassErrors` of the item itself).
    Control Panel is not offered: the specification names no setting for it. The test domain's GPOs have no preferences, so no real XML of these types could be read: the formats are the
    specification's examples. **Amendment 44 narrows this:** new files cannot be made, so these types are edited only in a GPO that already has the file.
41. **Name resolution policy, connection security rules and delegation are changed through the cmdlets that name the GPO.** `nrpt_list`, `nrpt_set`, `nrpt_remove` use DnsClient with
    `-GpoName` (and `-Server` of the controller the script runs on); `ipsec_list`, `ipsec_set`, `ipsec_remove` use the NetSecurity GPO session of the firewall (`Open-NetGPO`, `New-` or
    `Set-NetIPsecRule`, `Save-NetGPO`) and may add a Kerberos computer authentication set in the same session; `perm_set` and `perm_remove` use `Set-GPPermission`. Each change goes through the
    gates of every change (step-up, typed reason, versions, automatic backup, approval for a Default policy or a GPO linked at the domain root, to Domain Controllers or a site, audit with the text
    before and after). **Safeguards (decided in review):** a connection security rule that requires authentication and covers every address is refused unless the request says
    `acknowledgeAllTraffic`; only Transport mode is offered. Delegation: the script refuses to lower or remove SYSTEM, Domain Admins or Enterprise Admins (`protected_trustee`), refuses a
    change that leaves nobody with full control (`no_owner`) or nobody with Read or Apply (`no_reader`, MS16-072), and removing a permission is confirmed by typing the GPO's name.
    **Policy-based QoS (an earlier version of this amendment) is not built:** see amendment 44.
42. **Folder Redirection is edited through the backup and import path.** A new area, `redirection`, of `backup_read`, the plan and `backup_edit`: the file is `User\Documents & Settings\fdeploy1.ini`,
    Version One of [MS-GPFR] (section 2.2.2): a version section, a `Folder_Redirection` section of `GUID=SIDs` pairs, one `GUID_SID` section per pair with a hexadecimal `Flags` and the
    `FullPath`, `ParentFolder`, `RelativePath` and `ExcludeFolders` keys, with the flags and folder GUIDs of sections 2.2.2.2.1 and 1.9. `redirect.go` reads it into entries and applies `set` and
    `remove`: lines it does not know, the file's encoding and flag bits it does not own are kept, SIDs are appended (the first matching group applies). The older `fdeploy.ini` is not touched.
    The path check of the script (`Test-EditPath`) allows `&` in a name (the folder is `Documents & Settings`); a path is only ever data (amendment 44, security check), which re-pins every script. Migration
    `967xx_gpo_edit_plans_redirection` adds the area to the plan table's check. **The file must already be in the GPO** (amendment 44). *Not proven:* no GPO on the test domain has an
    `fdeploy1.ini`, and none can be made without the Group Policy Management Console, so no redirection was imported or read back, and the form of the version key is unanswered (the specification's prose says
    `VersionNumber`, its example `version`; an existing file's is kept). The example's `Flags=4001` with a path and no 0x1000 flag is read as "other options" and not changed.
43. **AppLocker is edited with Microsoft's AppLocker cmdlets.** `applocker_list` reads the policy with `Get-AppLockerPolicy -Domain -Ldap <LDAP path of the GPO> -Xml` and returns the collections, their
    modes, the rules and the SHA-256 of the policy text; `applocker_rule_set`, `applocker_rule_remove`, `applocker_mode_set` and `applocker_defaults` change the policy's XML with the XML object model (never by
    building text from a parameter) and write it with `Set-AppLockerPolicy -XmlPolicy <file in the agent's staging folder> -Ldap`. Every change names the hash it read (`baseSha256`) and is refused as
    `changed_meanwhile` if the policy is no longer that. A policy that cannot be read is never taken for an empty one. Rules by path, publisher and file hash are typed; other kinds are listed and can be removed.
    **Safeguards (decided in review):** enforcing a collection, or removing the last Allow rule for Administrators of an enforced collection, is refused (`would_block_all`). The repository's AST check read `-Ldap` as an
    abbreviation of `-LDAPFilter` and banned it; it now exempts the AppLocker cmdlets' own `-Ldap`, with a fixture for it and one that keeps it banned elsewhere. *Proven in amendment 44.*
44. **Run against a throwaway GPO on the test domain (2026-12-04), and what it found.** A GPO `EasyRMM-Proof-<date>` was made on the test domain controller, linked only to the `EasyRMM-Test` OU, and the catalogue
    scripts were run on it the way the agent runs them (a JSON document on standard input). It and a second throwaway GPO were then unlinked and deleted and the domain's Win11 computer refreshed. Results:
    * **Version bumps: yes.** The directory and SYSVOL versions rose by one for each name resolution rule change, connection security rule change, AppLocker change and `backup_edit`
      (an import also raised the user version by one).
    * **Name resolution, connection security, AppLocker: proven** (add, list, change, remove; the real object read back). A rule's text before and after is in the answer. The default rules, an audit-mode change, a refusal to enforce a
      collection with no Administrators rule, a refusal of a stale hash, and a rule whose path is `C:\Tools & More\*` (stored as written, nothing run) all behaved as designed. A connection security rule for a remote
      address is read back as `172.16.0.0/255.255.255.0`. Delegation: a change to the level a principal already had read back correctly; the refusals were not run on a principal that exists in the domain.
    * **Editing an existing preference file: proven, including on a client.** An item of an existing `Registry.xml` was changed and copied through `backup_read`, the plan engine, `edit_stage` and `backup_edit`
      (`verified`), and the Win11 computer, after `gpupdate /force`, wrote the changed value (`proof-by-easyrmm`) for an item whose action is Replace. The same refresh applied the AppLocker audit-mode policy there.
    * **Import-GPO ignores a preference file its backup does not list.** A new `ScheduledTasks.xml` put in the working copy was not imported (`verified` false). Listing it in `Backup.xml` (the extension list and the
      `GroupPolicyExtension` entries, with the extension and tool GUIDs read from the controller's registry) made `Import-GPO` fail with an access violation in GPMC's own code in every variant tried; changing only
      the extension list text was imported without error but copied nothing. **So EasyRMM does not make a file the GPO lacks** (the `create` field and `gpp.NewFile` are gone: a change names a file that is in the GPO, or is refused with
      "make the first item in the Group Policy Management Console"). This corrects amendments 16, 23 and 38, and applies to Folder Redirection too. Preference types whose file cannot be made this way can only be handled
      once the GPO has the file, which means the nested-XML types (Scheduled Tasks and the rest) could not be run for real: no GPO had one, and none can be made without the console.
    * **Policy-based QoS is not offered.** `New-NetQosPolicy -PolicyStore "<domain>\<GPO>"` failed with "The system cannot find the file specified" on this controller for every form of the store name tried, also for a GPO
      that has a registry policy file; reading (`Get-NetQosPolicy`) worked and returned nothing. The QoS scripts, actions, tab and tests were removed. The long-tail note says it is not editable here, and why.
    * **Two bugs the run found, fixed.** `backup_edit` read the manifest's `delete` property directly, which does not exist when false (the Go side omits it), so under strict mode **every** `backup_edit` failed since slice 3;
      it now reads it with `Get-Prop`. And `New-NetQosPolicy` refuses -1 for an action, so unset values are not passed (moot after the QoS removal). The "before" summary of `applocker_defaults` was computed after the change.
    * **Security check on `&` in a path.** Every place a request path reaches PowerShell was read: it is JSON on standard input, then a parameter or a string argument of a cmdlet (`Join-Path`, `GetFullPath`, `ReadAllBytes`,
      `SetAttribute`, the INI text), and the two native programs the scripts run (`secedit.exe`, `gpresult.exe`) take paths the script made in its own staging folder, not a request value. No script uses the call operator on a
      variable, `Invoke-Expression`, `Start-Process`, `cmd`, or builds a command line. Tests pin this for every script, and pin the path check with `C:\a & calc.exe`, traversals, drives, quotes, `$(...)`, backticks, `|`, `;` and line breaks.
    * **Not answered:** whether `Import-GPO` keeps an `fdeploy1.ini` and the form of its version key (no GPO has one); whether a client processes the nested-XML preference types (no GPO could have one).
    * **Not built:** bulk modeling, the Control Panel preference type, policy-based QoS.
45. **RSoP reads a named user's scope; two script defects found on a real computer are fixed (decided in review, 2026-12-04).** Amendment 37 left the user scope out on the belief that it needs a signed-in user's session. `gpresult /scope user /user DOMAIN\name /x <file> /f` reads the user's result as the computer holds it and needs no session of that user, only that the user signed in to the computer once. `group_policy.rsop_read` therefore takes one optional parameter, `user`: `DOMAIN\name`, a domain name and an account name of letters, digits, dot, dash and underscore (and a space or `$` in the account name), at most 128 characters, checked by the server and again by the script. It reaches `gpresult.exe` as one argument, never in a command line, and it does not name a computer, so ADR-0076's rule holds. The result gains `scope` and `user`; the console's "What applies to this computer" card has a "Show one user instead" box. The first run on a real domain-joined Windows 11 computer found two defects, now fixed: (a) `gen.sh` prefixed PowerShell automatic variables with `fn_`, so `$LASTEXITCODE` became `$fn_LASTEXITCODE` in the local policy scripts (it now keeps every automatic and preference variable, and a Go test fails if any script carries a prefixed one); (b) `rsop_read` called `Test-DomainJoined`, which only the local policy scripts carried (it is now its own helper file, `src/lib_domain.txt`, in both). The command check (`check-winmod-commands.ps1`) now also fails on a Verb-Noun command that the script does not define, that `Get-Command` does not resolve and that no role-module pattern covers.
46. **`pref_set` reads text back from `Registry.xml`; link state is kept apart from snapshots (decided in review, 2026-12-05).** On Windows Server 2025 `Set-GPPrefRegistryValue` stores a String or ExpandString one character short, and `Get-GPPrefRegistryValue` drops one more on read. Text preferences are now read from the GPO's own `Registry.xml` (read only; the product still writes no file in SYSVOL). After a write the stored text must equal the request; a short value is removed and written again once, and if it is still not exact nothing is reported as set (`value_not_stored`). The table `gpo_link_state` keeps where each read GPO is linked, apart from the snapshots that a change drops, for up to an hour; a change to the GPO's links or deleting it drops the row. The approval gate still fails closed for a GPO nobody read, and its answer says to read the GPO first. The firewall plan's diff lists `.pol` files one line per entry and names other binary files `(binary file)`, since jsonb refuses NUL.

47. **A first registry policy file is listed in the backup; `gpo_get` fills `links`; link changes keep the link state (decided in review, 2026-12-05; proven on a real domain).** (a) The import takes from a backup only the files its `Backup.xml` lists, and the side's extension list from there too, so the first firewall rule of a GPO that had no `registry.pol` was dropped (`verified:false`). `backup_edit` now lists a new `Machine` or `User` `registry.pol` under the Registry extension (`FSObjectFile` with its `Location`), and adds the Registry extension and its tool to `MachineExtensionGuids` or `UserExtensionGuids`, before the import. The domain then holds the file, `gPCMachineExtensionNames`, `versionNumber` and `GPT.INI` agree, and a Windows 11 computer in the linked OU applies the rule (gpresult lists the GPO; the rule is in the active store). Other new files are still not made (amendment 44). (b) `gpo_get` returned `links: []` because only the report links were filled; `links` now has the list's shape (target, kind, enabled, enforced, order), made from the GPO's report. (c) `link_add` and `link_remove` report whether the GPO is linked at the domain root, the Domain Controllers OU or a site after the change (`linksSensitive`); the hook keeps that in `gpo_link_state`, so the next change, or `gpo_delete`, needs no read first. Order, enabled and enforced changes do not change where the GPO is linked, so they leave the row; deleting the GPO drops it.
