# Privacy policy

Effective 20 November 2026. This policy covers the EasyRMM software
published by DHI Technical Services LLC in this repository: the server and
its web console, the EasyRMM agent, the patching engine and its EasyPatch
agent, and the deployment files.

## In short

* **EasyRMM is self-hosted.** It runs on your server and sends nothing to
  DHI Technical Services LLC or anyone else: no telemetry, usage
  statistics, crash reports, licence checks or update checks.
* **You control the data.** Everything EasyRMM collects goes to the server
  of the organization that installed it (the operator) and stays in that
  server's database and data directory. For personal data in it, the
  operator decides what is collected, who sees it and how long it is kept.
* **It contacts other systems only as configured.** This program will not
  transfer any information to other networked systems unless specifically
  requested by the user or the person installing or operating it. The
  downloads it makes on its own are of public data, listed
  [below](#connections-it-makes-on-its-own), and can be turned off.

We do not operate a hosted service, and we receive no data from
deployments. If you contact us (an issue, a pull request or a security
report on GitHub), GitHub's privacy statement covers what you send there.

## What the software collects

Each part sends what it collects only to the operator's own EasyRMM
server.

| Part | What it collects | Why |
|---|---|---|
| **EasyRMM agent** (on managed computers) | Host name, operating system and version, architecture, time zone; hardware: manufacturer, model, serial numbers, BIOS, processor, memory, disks; network interfaces with their MAC and IP addresses, gateways and DNS servers; installed software and its versions. Every minute: processor, memory and swap use, load, uptime, the number of processes and filesystem use. Whether MeshAgent is installed and running, the MeshCentral host its settings name and the last error it read. A copy of the agent's own program, kept on the computer for repairs. The output of scripts that technicians run on the computer | Inventory, monitoring and alerts, scripts and software deployment |
| **Agent logs** (the EasyRMM agent, sending its own log and lines it reads from the EasyPatch agent's log and MeshAgent's) | What the agents write about what they do: times, levels, messages and details such as **host names, user names, file paths, service names and error text**. Values of fields named like secrets (token, password, secret, key, authorization, cookie), enrollment tokens, bearer tokens and PEM blocks are removed on the computer before a record leaves it, and again on the server before it is stored. Logs are kept for **14 days** by default (the deployment's `EASYRMM_AGENT_LOG_RETENTION_DAYS`, 1 to 90) and at most 200,000 records per device per day. Only people with the `log.view` permission, Technicians and above, can read them; downloading them is recorded in the audit log. Verbose mode (Debug level) logs more, for 1 to 24 hours at a time, and turning it on is recorded too | Finding out why an agent does not do what it should, without signing in to the computer |
| **MeshAgent** (installed beside the agent) | What MeshCentral needs to open remote desktop, terminal and file sessions that technicians start; MeshCentral's own device information | Remote access, through the MeshCentral server in the same deployment |
| **EasyPatch agent** (patching) When EasyRMM repairs its own agent through patching, the EasyPatch agent also returns the newest 500 lines of the EasyRMM agent's, MeshAgent's and its own logs, redacted of secrets; the engine keeps them 14 days and EasyRMM keeps the last step's with the repair for 14 days. Logs can hold user names, paths and host names. | Operating system and hardware details, Windows Update settings, available, installed and failed updates, installed applications (for application updates on Windows), whether a restart is pending, and the **number** of signed-in users (not their names), to decide when to restart. EasyRMM also reads when the agent last checked in, to tell whether it needs repairing | Patching and patch reports |
| **Event logs, on demand** (the Event logs tab of a Windows computer) | When a technician opens the tab and searches, the agent reads the computer's own event logs and sends back **one page of events**: their times, sources, IDs, messages and values, which can hold **user names, host names, addresses, file paths and programs**, and the account a sign-in or a process belongs to. The page is kept **one hour** in a table the server's role cannot select from, for the person who asked only, and is then emptied. Technicians and above can ask for one computer's events at a time, **sign-in and process events outside the Security log included**, without command lines and scripts; the **Security log**, and command lines, scripts and service and task definitions, need the `log.view_sensitive` permission, held from Organization Administrator up. Each search is an audit record (the logs, filters, the **length** of the text searched, never an event or the text). A person can also save **filters** under a name (up to 50, never the text) and export events: CSV and JSON lines are made from the result they hold; a file of up to 100,000 events or an `.evtx` is made on the computer and **kept 24 hours in the database**, for the person who asked (an `.evtx` and a cleared log's backup need `log.view_sensitive` and a second factor), and every download is an audit record | Finding out why a computer misbehaves without signing in to it |
| **Server and console** | Accounts of the people who use the console: name, email address, a password hash, second-factor secrets (encrypted) and security keys' public keys; their sign-in sessions with IP address and browser; an audit log of who did what, from where, including remote sessions | Signing in, permissions and accountability |
| **The customer record** (typed in by technicians) | For each customer organization: its main phone, email, website, business hours and after-hours instructions; for each site: its address, hours and after-hours instructions. The instructions are free text and may name people to call and their numbers. Places within each site, such as buildings, floors, rooms and racks, by name. Contacts, the customer's staff: name, job title, email, office and mobile phone, a note, and whether they are the primary, secondary or emergency contact | Reaching the right person at a customer, knowing when they are open, and finding where equipment is |

**In the browser** the console sets only the cookies needed to sign in
(the session, a short-lived single sign-on cookie and the remote-access
grant) and keeps one setting in the browser's storage: the light or dark
theme. It loads no third-party scripts, fonts or trackers; its content
security policy forbids them.

**Script output** (what a script printed on a device) and a job's
arguments can hold whatever the script or the person who ran it put there.
Only Technicians and above of the device's organization or site can read
them, and every read is recorded in the audit log; Read-Only users see that
a script ran and how it ended, not what it printed
([Scripts and jobs](docs/operations/scripts-and-jobs.md#who-sees-output-and-arguments)).

**Contacts** are records of people at the operator's customers, not
EasyRMM accounts, and EasyRMM never emails or messages them. Someone at a
customer who also uses the console has an account of their own as well,
described in the row on accounts above. Only people with `doc.view` at
the customer's organization, or at the contact's site, can read contacts;
a site's people see that site's contacts and not the organization's own.

The audit log records each contact added, changed or deleted on its own,
by its ID: which fields were set or changed, the contact's priority
(primary, secondary or none) and whether they are an emergency contact,
but not their name, job title, email address, phone numbers or note.
When a contact becomes the primary one, the contact it replaces gets a
record of its own for its change to secondary. Contacts deleted with
their site or organization get no records of their own; the record of
that deletion keeps how many contacts and places were deleted with it,
and nothing else about them. Changes to the rest of the customer record
are recorded by the names of the fields that changed, not their values;
a place's record keeps its kind and the ID of the place it is inside,
not its name.

Contacts are kept until someone deletes them, or deletes their site or
organization, and can be exported with the **Contacts** report; the
audit log records each export, and that it was searched, but not what
was searched for ([The customer record](docs/operations/customer-record.md)).

**Retention** is up to the operator: metrics, alerts, job output, jobs and
the audit log are kept for the periods set in the deployment's `.env`
(`EASYRMM_METRICS_RETENTION`,
`EASYRMM_JOB_OUTPUT_RETENTION`, 30 days by default, `EASYRMM_JOB_RETENTION`,
`EASYRMM_AUDIT_RETENTION`), agent logs for 14 days by default
(`EASYRMM_AGENT_LOG_RETENTION_DAYS`, 1 to 90), and devices and accounts until someone removes
them. Alerts are kept for good, as the alert history: they hold device, site
and organization names and the e-mail addresses of who acknowledged or
resolved them, and stay when a device, site or organization is deleted. A
run's output can also be removed at once from its page.
A device moved to another organization leaves the old organization's
history behind: its job runs and audit records keep the organization they
were written for, and so do its alerts, so the new organization does not see
them.
A backup of the deployment, whether one the operator makes
([Backup and restore](docs/operations/backup-restore.md)) or one EasyRMM
takes automatically, such as before an upgrade, keeps the data as it was
when it was made, including contacts deleted since, until that backup is
deleted.

## Connections it makes on its own

None of these send data about the managed computers or the people using
EasyRMM. Like any download, they show the source the address of the
computer making the request.

| What | Where | When | How to stop it |
|---|---|---|---|
| TLS certificates | Let's Encrypt, or the ACME server you set | With automatic certificates (the default for a DNS name) | Use your own certificates or the server's own authority (`EASYRMM_TLS_MODE`) |
| MeshAgent installers | GitHub (MeshCentral's releases) | The first time MeshCentral starts | Needed for remote access |
| Vulnerability data | CISA's Known Exploited Vulnerabilities catalog (with its GitHub mirror), Microsoft Security Response Center's API, the Debian security tracker | Every 6 hours (the exploited catalog) or daily, by the patching engine | **Settings → Patching → Server**: vulnerability data off |
| Updates | Windows Update, Microsoft Update or your WSUS server on Windows; the apt or dnf repositories configured on Linux computers; winget's sources for application updates | When a computer scans for or installs updates, as its own operating system would | Patch policies (automatic installs, application updates) |
| winget itself | Microsoft's winget release on GitHub, or a copy on your server | Once, on a Windows computer without a usable winget, when application updates are on | Leave application updates off |

Only when the operator sets them up, EasyRMM also sends to: an email
server (alerts, password links, reports), webhook addresses (Slack,
Microsoft Teams or others), a syslog collector (audit forwarding), and
OpenID Connect sign-in providers. Authentik, when installed with
EasyRMM, runs in the same deployment.

## Downloads

EasyRMM's releases and container images are downloaded from GitHub
(`github.com`, `ghcr.io`), whose privacy statement covers those
downloads. Managed computers download the agents from the operator's own
server.

## Security

How EasyRMM protects this data is in the
[threat model](docs/security/threat-model.md); how to report a
vulnerability is in [SECURITY.md](SECURITY.md).

## Changes

Changes to this policy are made in this file, and its history is the
repository's history. A release's notes say when this policy changed.

## Contact

Open an issue on [GitHub](https://github.com/paulmataruso/EasyRMM/issues),
or, for anything you would rather not post publicly, use GitHub's private
vulnerability reporting described in [SECURITY.md](SECURITY.md).
