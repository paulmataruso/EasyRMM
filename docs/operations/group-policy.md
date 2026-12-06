# Group Policy

Group Policy is on the Roles tab of a domain controller that has the Group Policy Management tools (GPMC). Everything is done in
the console. EasyRMM calls only Microsoft's own Group Policy commands on the controller. It never writes the SYSVOL share or a
GPO's directory attributes itself. See ADR-0083.

## Who can do what

| Permission | Who | What |
|---|---|---|
| `gpo.view` | Technician and above | Read the GPOs, links, delegation and every setting. |
| `gpo.manage` | Organization Administrator, Super Administrator | Create, copy, rename, delete, back up, restore, security filtering, WMI filter, and every change to a setting. |
| `gpo.link` | Organization Administrator, Super Administrator | Link, unlink, order, enable, enforce, block inheritance. |
| `gpo.edit` | Organization Administrator, Super Administrator | Approve a second person's change. |

## Every change is safe the same way

- A backup of the GPO is taken first and kept on the server. The Backups list restores it.
- The console sends the version the GPO had when you read it. If someone else changed the GPO since, nothing is written
  ("changed by someone else"). Reload and try again.
- You give a reason (10 to 500 characters) and confirm with your second factor. The audit log keeps the reason, the
  versions before and after, the backup and the before and after of the setting.
- A change to a Default policy needs its name typed in full, and a second administrator. So does a change to a GPO that is
  linked at the domain root, the Domain Controllers OU or a site. A GPO the console has not read counts as linked there.

## The editor

A GPO opens in an editor laid out like the Group Policy Management Editor. Press **Edit** on a GPO row or in its details, or create a
GPO (it opens at once).

- **The tree** on the left has Computer Configuration and User Configuration, each with Policies and Preferences. Windows Settings holds
  Scripts, Security Settings (account and local policies, Event Log, Restricted Groups, System Services, Registry, File System,
  Firewall, Wireless and Wired, Public Key, AppLocker, Advanced Audit and others), Policy-based QoS and the Name Resolution Policy.
  Under Administrative Templates are the categories of the template store, then **Settings without a template** and **Registry
  policies and preferences**. A number beside a node is how many settings the GPO has there (matched by name, so a node can show
  none when it has some).
- **The list** on the right shows the settings of the chosen place. Double-click or Enter opens one. **New** appears wherever Windows
  allows adding. Administrative Templates places have an **All** and **Configured only** switch.
- **Pop out** opens the editor in a window of its own (one per computer and GPO), so you can keep the tree beside other work.
- **Pending changes**: the audit policy and the scripts collect edits before saving; a bar at the top counts them, with **Review
  and save** and **Discard**. A place with pending edits keeps them while you look at another.
- **What stays read-only, and why.** A place with no supported write command (Software Installation, wired and wireless network
  policies, IP security policies, Public Key policies, Network List Manager, Policy-based QoS) is in the tree, shows why once, and
  then lists what the GPO holds. Use the Group Policy Management Console for them.
- Every edit ends in the same dialog as before: reason, second factor, the typed name for a Default policy, and a second
  administrator where the GPO is linked at the domain root, the Domain Controllers OU or a site.
- **Event Log** (Security Settings): for each of the System, Security and Application logs, the maximum size (a multiple of 64 KB),
  how it is kept (as needed, by days, never overwritten), the days, and restrict guest access. A log kept by days needs the days.

## Registry policies and preferences

Open a GPO's **Settings**. Under the settings tree is **Registry policies and preferences**.

1. Choose Computer (HKLM) or User (HKCU), type a key such as `HKLM\Software\Policies\Contoso`, and press **Show**. The
   values under that key in this GPO are listed (up to 300).
2. **Change** a value, or **Not configured** to take it out of the GPO.
3. **Add a policy** sets a value that is enforced while the GPO applies. Tick "Disabled" to tell computers to delete the value.
4. **Add a preference** sets a value once: Create, Replace, Update or Delete. The computer or user can change it afterwards.

Types: String, ExpandString, DWord (0 to 4294967295), QWord, Binary (hexadecimal pairs, for example `0A1B`) and MultiString (one
item per line).

## Administrative templates

Open a GPO's **Settings**. **Administrative templates** shows every setting as the Group Policy Management Editor does.

1. Press **Load the templates**. The console copies the controller's template files (the domain's central store if it has one,
   else the controller's own PolicyDefinitions folder, in English) to the server in pieces, a few minutes the first time. Only
   files that changed are copied after that. The controller's files are only read. Press **Load again** after you add a
   template to the central store: it appears with no release of ours.
2. Find a setting by its name, a word of its explanation or its registry path. Pick Computer or User, a category on the left, and
   **Configured only** to see what this GPO sets.
3. Click a setting. Choose Not configured, Enabled (with its options) or Disabled. **Review and save** shows the registry
   changes, then asks for a reason and your second factor, as any change does.
4. **Extra registry settings** lists the values in this GPO that no loaded template describes, and edits them by key.

**Backups: Compare with now** lists what differs in registry policy between a backup and the GPO as it is now.

A GPO's **Details** says how many computers and users it reaches (before security filtering and the WMI filter, which are named).
**Modeling** lists which GPOs would apply to a computer and a user placed in containers you name. Resultant Set of Policy for a real
computer is not here.

## Security settings, audit policy and scripts

Open a GPO's **Settings**. **Security settings, audit policy and scripts** has four tabs.

- **Security options**: account, lockout and Kerberos policy, user rights (who has each right, as security identifiers) and the
  common security options. Change one, or take it out of the GPO (Not configured).
- **Groups, services, permissions**: restricted groups, a service's startup mode, and permissions on a registry key or a file.
- **Audit policy**: what each of the 60 audit subcategories audits. Change several, then save once.
- **Scripts**: startup, shutdown, logon and logoff scripts, in order. A script can be kept in the GPO (you paste its text, which is
  shown in full before it is saved) or at a path the computers can reach.

No Group Policy command edits these, so a change is made the way Microsoft's security baselines are applied: the GPO is backed up,
the changed files are put in a copy, and the copy is imported. EasyRMM never writes SYSVOL. **Review and save** shows the lines that
change, then asks for a reason and your second factor. A backup is kept first. If someone changed the GPO since you read it, nothing is
written. When the import is done the controller reads the GPO back; if the domain did not keep the change as written, the answer says
so and the Backups list restores the GPO. A second person approves a change to a Default policy or a GPO linked at the domain root, the
Domain Controllers OU or a site, as for any change; the approver's console sends the change to the controller before it runs.

## Firewall

In the same card, **Firewall** lists a GPO's Windows Defender Firewall rules and the Domain, Private and Public profiles. **Add a rule**,
**Change** or **Remove** one, or **Change** a profile (on or off, default inbound and outbound action, logging). A change uses
Microsoft's own GPO session for the firewall, keeps a backup of the GPO first, and is checked, approved and audited like any other change.

If saving a rule that way fails on your domain, open **Rules by import**. It reads the rules from a backup of the GPO and puts the changed list back
with Microsoft's import, with the same review, backup and checks as Security Settings. It takes the same fields. It does not offer
connection security rules, and a rule whose text this editor cannot read is kept as it is.

## Preferences

In the same card, **Preferences** lists the items of each preference file the GPO has (Drive Maps, Files, Printers, Scheduled Tasks and
so on), each with its action and its item-level targeting. **Disable** or **Enable**, **Copy**, **Up** and **Down** (the order they
apply in), **Remove**, and **Change**: its name, its properties as name and value, and its targeting as filters joined with AND or OR,
each with NOT. **Add an item** makes a new one: choose the type (Drive maps, Printers, Files, Folders, Environment variables, Ini files,
Shortcuts, Network shares, Services, Local users and groups, Data sources, Devices, Registry items or Applications), give it a name and its
properties as name and value (the attribute names Microsoft's specification MS-GPPREF gives the kind, such as action, path and letter for a drive
map), and its targeting. A copy of an item is another way to add one. Scheduled tasks, Folder options, Power options, Internet settings, Network
options, the Start menu and Regional options are handled too. Where a kind keeps settings as elements (a task's triggers and actions, a TaskV2's
whole task) the dialog has an editor for them, with a starting point for a task. EasyRMM changes the preference files a GPO has; it cannot make the
first file of a type, because the import it uses ignores a file the backup does not list. Make the first item of a type in the Group Policy
Management Console. EasyRMM never writes a password: an item that holds a stored password is flagged, cannot be changed or copied here, and can be removed.

## Network policy

**Network policy** in the same card has two parts. **Name resolution** lists the Name Resolution Policy Table rules (namespaces, the name servers
they go to, DNSSEC). **Connection security** lists the connection security (IPsec) rules and adds, changes or removes one: inbound and outbound authentication (none, request, require),
addresses, and Kerberos authentication for the computer. A rule that requires authentication for all traffic is refused unless you confirm it covers
everything: it cuts off a computer that cannot authenticate, so start with Request. Each change keeps a backup of the GPO first and is approved
and audited like any other. They use Microsoft's own commands for a GPO (the DnsClient and NetSecurity modules), never a file in SYSVOL.

## AppLocker

**AppLocker** lists the five rule collections (executable files, Windows Installer files, scripts, DLL files, packaged apps) with their enforcement mode, and
the rules. **Add a rule** by path, by publisher or by file hash, **Change** or **Remove** a rule, **Add the default rules** (everyone may run what is in the
Windows and Program Files folders, Administrators may run everything) or **Change mode** (not configured, audit only, enforced). An enforced collection blocks
whatever no Allow rule covers, so a change is refused when it would leave a collection with no Allow rule for Administrators. Run a collection in audit
mode first. A change is refused when someone else changed the policy since the page read it. It uses Microsoft's AppLocker commands for a GPO.

## Folder redirection

**Folder redirection** lists which folders the GPO redirects, for which group. **Redirect a folder** to a UNC path on a file server (use `%USERNAME%` so each
person gets a folder), back to the default place, or under another folder, with the options to move the contents, give the user exclusive rights, move the
contents back when the policy stops applying, and keep some folders where they are. It changes the file for Windows Vista and later (`fdeploy1.ini`) through a
backup and Microsoft's import, with the same review, backup and read-back as Security Settings. EasyRMM does not make the file share or set its permissions.
It changes the file a GPO has; the first redirection of a GPO is made in the Group Policy Management Console, because the import ignores a file the backup does not list.

## Delegation

In a GPO's details, **Add a permission** and **Change** or **Remove** on a row set who may read, apply, edit, or edit and delete and change the permissions
of the GPO. SYSTEM, Domain Admins and Enterprise Admins keep full control. A change is refused when it would leave nobody who can edit the GPO or nobody who can
read it (the GPO would stop applying).

## Areas that are not edited here

A GPO's settings list shows every area the GPO has. Some are **read-only for good**: no supported command changes them (Software
Installation, wired and wireless network policies, IP security policies, Public Key policies, Network List Manager). A GPO that has them
is safe to change in the other areas. Use the Group Policy Management Console for them. Policy-based QoS is not edited here either: its commands failed on a
test domain. The Name Resolution Policy Table, AppLocker and Folder Redirection are edited here (see above).

## Local policy (a computer outside a domain)

Every Windows computer's page that is not a domain controller has a **Local policy** tab (for someone with the Group Policy view
permission). It shows the computer's own Security Settings and, below them, its own administrative templates with the state of its local
policy files.

- **Security settings**: the same typed settings as for a GPO (password and lockout policy, user rights, security options). **Change** one,
  **Review and apply** to see the lines that change, give a reason and your second factor. The change is made with Microsoft's
  `secedit` and read back. It changes the computer's local security database; it shows in the local security policy tool but is not a
  Group Policy object. Only a computer that is **not joined to a domain** can be changed (a domain's GPO would override it); on a joined
  computer the tab is a read-only view and says so. The local policies for Administrators, for non-Administrators and for one user are
  not offered.
- **Administrative templates of this computer**: the computer's own template files are copied (press **Load the templates**), and each
  setting shows whether the computer's local policy files set it. On a computer that is not joined to a domain, open a setting and
  **Review and save** to change it: the change is made through Microsoft's local policy object, the policy is saved and read back, and
  it needs a reason and your second factor like the Security settings.
- **What applies to this computer**: the Group Policy objects that reached the computer (in the order they win), why one did not apply
  (it could not be read, access was denied, a security or WMI filter left the computer out, or its link is disabled), how each part ran,
  and the template settings that took effect. It is read on the computer itself with `gpresult`, for the computer's settings only (a
  user's need that user's session). Press **Read again** to refresh it.

There is no second-person approval for a local change. Use the Group Policy Management Console for those.
Software Installation, wired and wireless network policies and IP Security policies have no supported write API; they are shown
read-only.

## What has been tested

Every script is tested on sample output and by Microsoft's command check in CI (each parameter exists). The two template-copy
scripts (`admx_manifest`, `admx_fetch`) have run on a real domain controller (read-only) and their real output is the test sample.
Run on a test domain (2026-12-04, a throwaway GPO linked to a test OU, ADR-0083 amendment 44): the name resolution, connection security and AppLocker scripts, `backup_read`, `edit_stage`
and `backup_edit` on an existing preference file (a Windows 11 computer applied the result). Not run on a domain yet: the firewall scripts, delegation on a domain principal, the Folder Redirection edit, the
nested-XML preference types, `local_secedit_read`, `local_secedit_apply`, `local_policy_apply`, `pol_read` and `modeling`. `gpo_affected`'s site walk, `rsop_read` and the template-copy scripts have run on a real
domain controller (read-only).
