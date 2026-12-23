# ADR-0118: Warranty and operating system lifecycle

* Status: Proposed (2026-12-22).
* Asked for by the owner: the "warranty and lifecycle" item of his twelve MSP features (warranty alerts, vendor APIs,
  operating system end of life). The design below was decided in the build and can be overturned by him.
* Builds on: ADR-0066 (asset record), ADR-0019 and ADR-0085 (alerts, suppressions), ADR-0029 (reports), ADR-0009
  (agent protocol levels), ADR-0112 (outbound lookups through the address policy).

## Context

The asset record already kept a hand-entered warranty date, a vendor status, an "OS end of support" date and judged each
as active, expiring (within 90 days) or expired. Nothing filled them in, nothing alerted on them and no view showed them
across organizations.

## Decision

### One record, more sources

Nothing new holds dates. `asset_field_values` gains two sources beside `agent` and `manual`: `vendor` (the maker's
service) and `catalog` (the lifecycle table). For `warranty_expiry`, `warranty_status` and `os_eol_date` the order is
manual, vendor, agent, catalog. Every value keeps its state (reported, unknown, unsupported, unavailable), reason and
time, and the console names the source in use. The asset list's filters, imports and reports follow without change.

A failed lookup (unreachable, rate limited, refused) keeps the last good value. A lookup the maker answered with "not
known" says so and clears the vendor date.

### On the computer

The Windows agent reads only what a maker's tool already wrote, through WMI, and installs or runs nothing:

| Maker | Source | What is read |
|---|---|---|
| Lenovo | `root\Lenovo`, `Lenovo_WarrantyInformation` (Commercial Vantage, policy "Write warranty information to WMI") | StartDate, EndDate |
| Dell | `root\dcim\sysman`, `DCIM_AssetWarrantyInformation` (Dell Command \| Monitor) | WarrantyStartDate, WarrantyEndDate |
| HP | `root\HP\InstrumentedBIOS`, `HP_BIOSSetting` "Born On Date" (firmware) | the build date only, not a warranty |

The inventory field `warranty` is sent only to servers of protocol level 2 or higher. Linux computers report nothing;
the vendor lookup covers Dell and Lenovo there.

### Vendor services

* **Dell**: OAuth 2.0 client credentials at `apigtwb2c.us.dell.com/auth/oauth/v2/token`, then
  `GET /PROD/sbil/eapi/v5/asset-entitlements?servicetags=...`, 50 tags a request. The cover's end is the latest
  entitlement's. Access is granted through TechDirect.
* **Lenovo**: `GET https://supportapi.lenovo.com/v2.5/warranty?Serial=...` with a `ClientID` header, one serial a
  request. Lenovo issues the ClientID.
* **HP**: none. HP's warranty tooling and API are licensed for "bureau use" terms that need legal review, so EasyRMM
  uses neither and records HP lookups as unsupported with that reason.

Neither Dell nor Lenovo publishes its reference openly. The shapes above come from these public descriptions and are
**unproven against the live services**:
[Dell community, authentication](https://www.dell.com/community/en/conversations/automation/asset-api-authentication/65bfa3f70658ac4637d64c7a),
[Dell community, warranty](https://www.dell.com/community/Systems-Management-General/How-can-I-programmatically-get-server-warranty-information/m-p/8281554),
[PowerShell Gallery DellWarrantyServiceTag](https://www.powershellgallery.com/packages/DellWarrantyServiceTag/0.1/Content/DellWarrantyServiceTag.psm1),
[PoshLenovo](https://github.com/Protirus/PoshLenovo),
[ServiceNow, Lenovo warranty](https://www.servicenow.com/docs/r/xUi4EDRoQXDqROOshinXwQ/d~Fdg1Af_6KlhlFgHVKUMA),
[Lenovo CDRT, warranty in WMI](https://blog.lenovocdrt.com/collecting-and-storing-lenovo-warranty--information-to-azure-monitor/),
[Dell Command | Monitor asset profile](https://www.dell.com/support/manuals/en-us/command-monitor/dellcommandmonitor_ug_10.6/asset-profile?guid=guid-e003d481-6a61-4172-a339-573bf375f170&lang=en-us)
(a [2025 report](https://www.dell.com/community/en/conversations/omci-openmanage-client-instrumentation/dell-command-monitor-warranty-info/67f7f72b1f413b3c1afbe78b)
says newer versions no longer fill that class).

**Credentials and what leaves the server.** Credentials are platform-wide (`settings.manage`), sealed with the server's
master key like other integration secrets, never returned, and resealed on key rotation. Entering them is what turns
lookups on: the serial numbers of that maker's assets, in every organization, are then sent to it. Requests go only to
the two named hosts, over HTTPS, through the address policy, with no redirects.

**Pacing and cache.** A pass runs every 15 minutes, at most 200 assets a maker, 2 seconds between requests. An answer is
kept 30 days (and asked again the day after cover ends), a failure is retried after a day, a changed serial is due at
once, and "Look up now" (`doc.manage` at the asset's site) is served from the cache within a minute of the last lookup.
Changing credentials, each pass that asked something and each manual lookup are audited. Virtual machines and retired or
disposed assets are not asked about. One server at a time runs a pass (advisory lock).

### Operating system lifecycle

`server/internal/oslife/table.json` ships in the server: Windows 10 and 11 by build and servicing track (Home/Pro,
Enterprise/Education, LTSC, IoT LTSC), Windows Server, Ubuntu, Debian, RHEL, AlmaLinux, Rocky, Fedora, CentOS,
openSUSE Leap, SLES, Amazon Linux, Oracle Linux, Alpine, Linux Mint and macOS. Each row has its source page and the day
it was read; the newest is the table's date, shown in the console. The rows were taken from
[endoflife.date](https://endoflife.date) (MIT licensed), which cites each vendor's lifecycle page. A release updates the
table; the server rewrites every asset's `catalog` value at start and daily.

The date is the end of free security updates: Ubuntu standard support (not Ubuntu Pro), Debian LTS, RHEL maintenance
(not ELS), Windows servicing or extended support (not paid ESU). Someone with paid extended support enters that date by
hand. A release not in the table, and a macOS release Apple has not dated, is unknown; a rolling distribution is
unsupported.

The state shown is supported, ending soon (within 90 days, the asset record's existing rule), ended, unknown or
unsupported.

### Alerts and views

Two policy kinds, `warranty` and `os_support`, whose threshold is days before the date (1 to 730). Organizations and
sites set their own with ordinary alert policies; acknowledge, resolve, suppress and notification rules are the usual
ones. An alert stays open after the date passes and resolves when the date moves past the threshold, is removed, or the
asset is retired. No date opens nothing. An asset with no device has no alert.

The fleet view is the "Warranty and lifecycle" report (`doc.view` and `report.view`): filters, CSV and scheduled email.

## Still to prove on real machines and accounts

* Dell and Lenovo API credentials: token, request and response shapes.
* A Lenovo computer with Commercial Vantage's warranty policy on (date format in WMI), a Dell computer with Dell Command
  | Monitor, and an HP computer for "Born On Date".
