# Reports

**Reports** in the main menu answers fleet-wide questions from what EasyRMM
already knows: inventory, installed software, health measurements, alerts
and patching. Each report is a table to read in the console or download as
CSV for a spreadsheet. The design is in
[ADR-0029](../architecture/adr/0029-reports.md).

| Report | One row per | Answers |
|---|---|---|
| Device inventory | Device | What hardware and operating systems a client has; serial numbers for warranty checks; which agents are old |
| Installed software | Package or program on a device | Which devices have a program, and which version (search for its name) |
| Device health | Device | Which devices have not checked in for a while, are running out of disk space, or have failing disks, a failed drive self-test or a worn battery |
| Security | Device | Whether each Windows and Linux device meets its security policy, with a score and the reasons |
| Compliance | Device | Each device's stored compliance results in the packs its organization selected: how many meet, do not meet or cannot be told, how many are too old to count, and the score. It starts no scan |
| Disks | Disk | Each disk with its health and why, temperature, wear, power-on hours and last self-test, as its agent last read it |
| Alert history | Alert | What went wrong over a period, how long it lasted, and how it ended |
| Contacts | Contact of an organization or a site | Who to call at each customer, how, and who is primary or for emergencies ([The customer record](customer-record.md#contacts)) |
| [Monthly device counts](#monthly-device-counts) | Organization or site, and month | How many devices to bill a customer for |
| Patch compliance | Device | Which devices are up to date, and which miss required, exploited or failed updates, wait for a restart or run an unsupported operating system; why a device is not patched |
| Patch installations | Update a job finished with on a device | What was installed over a period, what failed and why, and who asked for it |
| Monthly patch reports | PDF, per organization and month | A report to keep or send to a client (see [Patch reports](#patch-reports)) |

## Filters

Every report narrows to an **organization** and a **site**. Device
inventory, installed software and device health narrow to a **platform**
(Windows or Linux).

* **Device inventory**: a device's name or host name contains the search.
* **Installed software**: the package or program name contains the search
  (`openssl`, `chrome`).
* **Device health**: **Not seen for** (a day, a week, 30 or 90 days or
  more; devices never seen count) and **Fullest disk** (80%, 90% or 95%
  full or more). Its hardware columns (CSV too) are the Devices list's states in
  one word for the worst, from the last hardware reading: **Disk health**,
  **Disks failing or warning** (a count), **Hottest disk (°C)**, **Latest drive
  self-test** (Failed if any listed disk's latest completed test failed, else
  Passed, else empty), **Other hardware health** (batteries, memory, sensors,
  RAID) and **Battery worn** (the most worn battery, in percent). They are empty
  for a device the agent has not reported hardware for. Disks the report no
  longer lists count in **Disk health** (as unknown) and nowhere else.
* **Alert history**: **Opened in** (the last 7, 30 or 90 days, or the last
  year) and **Severity**.
* **Contacts**: a contact's name or email contains the search. With a
  site chosen, the site's contacts; with only an organization, the
  organization's own and every site's.
* **Patch compliance**: **Platform**, **Compliance** (up to date, updates
  missing or failed, restart needed, scan out of date, never scanned) and a
  device's name or host name.
* **Patch installations**: **Finished in** (the last 7, 30 or 90 days, or
  the last year), **Category** and **Result** (installed, failed, skipped,
  cancelled); the search matches the device, the update's title or its KB.

The filters are part of the page's address, so a report can be bookmarked
or shared with someone who can see the same devices.

## Who can see what

Every built-in role holds `report.view`. A report lists only devices in
organizations and sites you can see, and needs the permission for what it
lists there: `device.view` for inventory and health, `software.view` for
software, `alert.view` for alerts, `doc.view` for contacts, `patch.view`
for the patch reports. A role over one site lists that site's contacts,
not the organization's own. The
compliance trend and monthly reports describe whole organizations, so they
need `report.view` and `patch.view` over the organization: a role over one
site sees its devices in the compliance and installations reports only.

## Downloading

**Download CSV** downloads the report as filtered, with every row (the
console shows the first 1,000). A report stops at 100,000 rows and says
so; narrow it with the filters.

* UTF-8 with a byte order mark, so Excel reads accented names correctly.
* Times are in UTC, as `2026-11-16 13:53:07`; the header says *(UTC)*.
* Numbers are in the unit the header names: GiB, %, days, hours.
* A cell that would start with `=`, `+`, `-` or `@` begins with an
  apostrophe, so that a name chosen on a managed computer cannot run as a
  formula when the file is opened. That includes a phone number written
  with its country code, such as `'+1 555 0100`: phone numbers are free
  text, so one can hold a formula too, and a spreadsheet would read even a
  real one as a sum or drop its `+`. Some spreadsheets show the
  apostrophe; remove it before dialling or importing the number elsewhere.

Each download is recorded in the audit log as *Downloaded report*, with the
report, its filters and the number of rows. The search is recorded as
`q` for **Installed software**, where it is a program's name. Where it can
be a person's name or email address (**Device inventory**, whose names are
often their users', the two patch reports, and **Contacts**), the record
says only that there was one (`searched`), since the audit log cannot be
edited.

The console reads them from
`GET /api/v1/reports/{devices|software|health|alerts|patch-compliance|patch-installations|contacts|device-counts}`
(JSON) and `…/csv`, with `organizationId`, `siteId`, `platform`, `q`,
`offlineDays`, `diskPercent`, `days`, `severity`, `compliance`, `category`,
`result`, `month` and `breakdown` as query parameters.
Like the rest of the API they need a signed-in session; EasyRMM has no API
keys yet.

## Monthly device counts

**Monthly device counts** says how many devices each organization had in a
calendar month, to bill from. It holds counts only: no prices and no
invoices. The design is in
[ADR-0122](../architecture/adr/0122-monthly-device-counts.md).

Choose the **Month** (the last full month unless you choose another; the
current month reads *So far*) and one row for each of the **Organizations**
or **Sites**. **Organization** and **Site** narrow it as on every report. It
needs `report.view` and `device.view`, and adds up only the sites you have
them at.

| Column | What it counts |
|---|---|
| Devices enrolled | Every device enrolled at any time in the month, also one removed during or after it |
| Checked in | Those whose agent checked in during the month |
| Workstations, Servers | The enrolled devices by kind, as the device list shows it |
| Windows, Linux, macOS, Other OS | The enrolled devices by operating system |

* Months begin and end at midnight **UTC**, not in your time zone.
* Only devices with the EasyRMM agent count. Requests still waiting for
  approval, computers only MeshCentral knows and Quick Assist computers do
  not.
* A Hyper-V virtual machine with the agent is a device like any other. One
  without the agent is not counted.
* A device moved to another organization counts for **both** in that month.
  Moved between sites, it counts once, at the later site.
* A computer enrolled again counts once when the server can tell it is the
  same computer (it reports the same MeshAgent). Otherwise, remove and
  enroll again in one month and it counts twice.
* An agent uninstalled by hand stays counted as enrolled until you remove the
  device.

**Record** says how far to trust a line. *Complete*: the whole month was
recorded. *Recorded from* a date: recording began during the month, so
devices removed before that date are missing. *Not recorded*: the month is
from before this feature (or the server did not run in it); nothing is
estimated and the counts are empty. *No longer kept*: months are kept for
36 months.

**To have it emailed every month**, open **Schedules**, choose **New
scheduled report** and the report **Monthly device counts**. It is set to
monthly on day 2; each send covers the month before. Keep it on day 2 or
later, so that the month is over in UTC too. A scheduled report belongs to
one organization, so make one for each customer to be mailed; for every
organization in one file, choose no organization on the report and
**Download CSV**.

## Patch reports

<picture><source media="(prefers-color-scheme: light)" srcset="../images/patch-reports-light.png"><img src="../images/patch-reports.png" alt="Reports, Patch compliance: the organizations' compliance trend over 30 days, dipping after Patch Tuesday and recovering, above each device's compliance, missing and failed updates"></picture>

The patch reports read the patching engine when they are opened
([Patching](patching.md)).

* **Patch compliance** is the device list on Patching as a report, with
  the operating system's build and support status from the engine's OS
  lifecycle data. A device the engine does not patch says why: its agent is
  not installed, failed to install or is being removed, or patching was
  stopped. Above the table, the **Compliance trend** adds up, day by day,
  the organizations in view you see whole; choosing a site does not narrow
  it.
* **Patch installations** lists each update the install jobs finished
  with, newest first: when, on which device, the update and its KB, its
  category, the result with the engine's reason for a failure or a skip,
  whether it needed a restart, and who asked for the job. It reads at most
  5,000 rows and says so.
* **Monthly patch reports** lists the PDFs the engine made of organizations'
  months, by hand or on a schedule, with whether each was emailed. Making,
  emailing and deleting one needs `patch.manage` over the organization;
  schedules, under Settings → Patching → Report schedules, need
  `patch.configure`. How email is sent, and what each action records in
  the audit log, is in [Patching](patching.md#reports).

The trend and the monthly reports come from
`GET /api/v1/patching/reports/trend` (`organizationId`, `days` from 7 to 365)
and `/api/v1/patching/reports/monthly` (`POST` with `organizationId`,
`year`, `month` and `includeEndpointList` to make one; `…/{id}/pdf`,
`POST …/{id}/send` with `recipients`, `DELETE …/{id}`); schedules from
`GET /api/v1/patching/report-schedules` and `PUT …/{organizationId}`.
`GET /api/v1/patching/reports/mail` says, as `withheld`, why the engine
emails no reports while a Microsoft 365 application signs in to EasyRMM's
mail server ([Mail](mail.md#microsoft-365)); sending one then answers
`409 mail_withheld` with that reason, and a report whose email failed for
it says so in its `lastError`.

