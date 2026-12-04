# ADR-0078: The compliance engine

* Status: Accepted (2026-11-26, after an independent review). Implemented:
  slices C1 to C5 (the control library, results, the fix queue, assessment
  with SPRS and OSCAL export, SSP, POA&M and evidence) and the packs CMMC L1
  and L2, NIST SP 800-171, HIPAA, GDPR (indicative) and a CIS cross-reference.
  Not built: NIST SP 800-53, the Cybersecurity Framework and SOC 2. The CIS
  and GDPR content awaits the owner's clearance.
* Asked for by the owner on 2026-11-24
  ([requirements](../requirements/2026-11-24-compliance-engine.md), verbatim
  and binding) and again on 2026-11-26 (the end goal, below). Everything
  marked *decided in review* is the writer's call and the owner can overturn
  it. Everything marked *owner decision* is open.
* Builds on: [ADR-0054](0054-hardening-windows-computers-and-servers.md)
  (Windows hardening: check, apply, undo; its W1 is built, its W2 is
  planned), [ADR-0051](0051-hardening-linux-computers.md),
  [ADR-0073](0073-windows-management-modules.md) (the `winmod` job kind,
  typed actions, step-up), [ADR-0072](0072-what-each-page-shows.md) (where
  pages go), [ADR-0007](0007-hash-chained-audit-log.md) (audit),
  [ADR-0066](0066-customer-documentation-and-assets.md) (stored files), and
  `server/internal/devscope`.
* Amends ADR-0054 (its *Basis* wording rule and its *Lock-out guards*; see
  *Amendments to ADR-0054*).
* The detail lives in four appendices under
  [`docs/architecture/compliance/`](../compliance/):
  [data model](../compliance/data-model.md) (deliverables 3 to 6 and the
  migrations), [examples](../compliance/examples.md) (7 to 9),
  [licensing and legal](../compliance/licensing-and-legal.md) (1, 10 and 11).

## The end goal (owner, 2026-11-24 and 2026-11-26)

Pick a framework (HIPAA, GDPR, NIST, SOC 2 TSC, CMMC, and others that are
useful). EasyRMM checks each computer against what a computer can verify. For
every gap it offers a fix, and the administrator applies it item by item. CMMC
also gets a full SSP, POA&M and evidence workflow in the console, written by
us. CIS settings are included, as our own checks cross-referenced by CIS
recommendation number.

The owner's words on fixes: *"No if they want to enable something they can,
its there fault if they screw it up. We warn them, and make them do it by
having to agree."* So there is **no check-only list**. Every fix is offered
with a warning and an explicit agreement; the riskiest need a typed one.

## Deliverables of the requirements document, section 8

| # | Deliverable | Where |
|---|---|---|
| 1 | Assessment of the CIS licensing implications | [licensing and legal](../compliance/licensing-and-legal.md#1-assessment-of-the-cis-licensing-implications) |
| 2 | Recommended architecture | this ADR, [section 2](#2-recommended-architecture) |
| 3 | Security control data model | [data model](../compliance/data-model.md#3-the-security-control-data-model) |
| 4 | Framework mapping model | [data model](../compliance/data-model.md#4-the-framework-mapping-model) |
| 5 | Licensing metadata model | [data model](../compliance/data-model.md#5-the-licensing-metadata-model) |
| 6 | Content package architecture | [data model](../compliance/data-model.md#6-the-content-package-architecture) |
| 7 | Independently authored Windows check | [examples](../compliance/examples.md#7-a-windows-check) |
| 8 | Independently authored Linux check | [examples](../compliance/examples.md#8-a-linux-check) |
| 9 | One check mapped to CIS, NIST 800-171 and CMMC | [examples](../compliance/examples.md#9-one-check-three-frameworks) |
| 10 | Commercial distribution strategy | [licensing and legal](../compliance/licensing-and-legal.md#10-commercial-distribution-strategy) and [section 10](#10-commercial-builds-and-the-build-time-check) below |
| 11 | Licensing and legal risks needing review | [licensing and legal](../compliance/licensing-and-legal.md#11-licensing-and-legal-risks-needing-review) |

The requirements document asks for these *before any structural change*. This
ADR is that proposal; nothing structural is built until it is accepted.

## Context

* **What exists.** The Windows hardening script and its 140 or so settings
  (`server/internal/jobs/hardening/windows-settings.json`), the Linux script,
  the generated "related controls" tables (`controls/related.json`: STIG,
  CCI, NIST 800-53, 800-171, ISO), `device_hardening` (a state per device and
  module), the `hardening` job kind, and `device.harden`. ADR-0054's W1
  (check) is built. W2 (apply and undo, with read-back) is planned and is the
  base of every fix here.
* **What does not exist.** Anything that says what a *framework requirement*
  needs, the licence of a piece of content, a result per control rather than
  per module, a queue of fixes, or an assessment record (scope, statements,
  evidence, POA&M).
* **Constraints that bind the design.**
  * ADR-0054 *Basis*: no CIS text, no Wazuh content, no claim of compliance.
    The owner has since asked for CIS cross-references and for the word
    "CMMC"; both need the amendments below and a legal review gate.
  * The product is source-available (FSL-1.1-ALv2) and sold to MSPs; it must
    be distributable commercially without inheriting a non-commercial or
    copyleft licence from any content.
  * ADR-0037 allows only permissive dependencies. nealfennimore/cmmc (Elastic
    License 2.0) and the Wazuh policies (GPL) are therefore ideas at most.
  * Every row is per organization with row-level security
    (`00001_core.sql`), and every new automatic behaviour obeys
    `devscope.Allowed`.

## Decision

### 1. In short

1. **One control library, written by us.** A *control* is one technical
   setting or condition, named by what it is (`win.accounts.password-history`),
   with a detector, a fix, an undo, a risk tier, and provenance. It carries
   no framework text.
2. **Frameworks are data packs.** A pack maps a framework's requirement ids
   to controls. One control maps to many frameworks, and a mapping says how
   far it goes (`satisfies_objective`, `evidence_for`, `related`), so a
   passing control never implies a passing requirement.
3. **Every piece of content has a licence class and provenance**, checked at
   load and at build. Restricted content cannot enter a commercial build.
4. **Scans reuse the existing executors** (hardening script, `winmod`
   actions, Linux script, stored facts); the engine adds the library,
   per-control results, scope and roll-ups.
5. **The fix queue** turns each failed control on each host into an item that
   an administrator agrees to individually, with a risk tier, a warning,
   typed confirmation for tier 3, undo, optional second-person approval, and
   audit.
6. **CMMC gets an assessment workspace**: scope, statements, objective
   determinations, evidence, attestations, POA&M, SSP, a SPRS range (never a
   single figure unless fully assessed), and OSCAL export.
7. **The word "compliant" is never used.** Wording rules are in section 9.

### 2. Recommended architecture

Deliverable 2. Six parts, all in the server; the agent does not change
except for the new check scripts of C3 (the agent runs scripts it is sent).

```
 packs (data)              library (our checks)             executors (exist)
 framework, profile,       control: detect/fix/undo,        hardening job (ADR-0054/0051)
 mapping, xref,            tier, provenance, licence        winmod actions (ADR-0073)
 customer-licensed         ---------------------------      Facts / stored snapshots
        |                           |                       server-side data (e.g. MFA state)
        v                           v                               ^
   Pack loader --------> Control library <---- Scan planner ---------+
   (licence check)             |                    |
                               v                    v
                        Results (per device, control)  --> Roll-up per requirement,
                               |                           objective, org (scope-aware)
                               v                                   |
                          Fix queue --> hardening apply/undo   Assessment workspace
                          (agreement, approval, audit)         (C5: SSP, POA&M, evidence,
                                                                SPRS range, OSCAL)
```

* **A. Compliance engine** (`server/internal/compliance`): the scan
  planner, result ingester, roll-up and the fix queue. It never runs a
  script of its own. It asks an *executor* to read or change one control and
  stores the typed answer.
* **B. Control library** (`compliance/library`, embedded data): controls as
  data plus, for Windows, entries in the existing hardening settings file
  (a control with `executor = hardening` names a setting id there). Each
  control has an implementation, detection logic, expected value, our own
  remediation text, severity, applicability, references and provenance.
* **C. Framework mapping layer**: packs of mappings, many-to-many, each with
  a relation strength. The framework's own assessment criteria (objectives)
  are kept; a mapping to a requirement is never a determination.
* **D. Assessment profiles**: a profile is a named list of controls and
  parameters for a platform ("Windows 11 Security Baseline", "Windows Server
  2022 Security Baseline", "Ubuntu Server", "Debian Server", "RHEL", "Network
  infrastructure", "CMMC Level 2 Assessment", "NIST 800-171 Assessment").
  Profiles reference controls; they never copy them.
* **E. Remediation engine**: the fix queue over ADR-0054 W2 apply and undo,
  with before-and-after reads, rollback, logging and approval (section 6).
  Manual remediation text is shown where no apply exists.
* **F. Licensing layer**: classification, provenance, the pack loader's
  checks and the build-time check (section 10).

*Network infrastructure* (the profile in the requirements) has no executor:
EasyRMM has no collector for switches or firewalls. The profile exists as a
manual-assessment profile (attestation per control) until a collector does
(*decided in review*; no agent or network scanner is promised here).

### 3. Data model, mapping model, licence metadata, packs

Deliverables 3 to 6 are in the [data model appendix](../compliance/data-model.md),
with the SQL of every migration. The decisions this ADR rests on:

* **Controls are global and read-only** (like `controls/data` today); they
  ship in the server image and are loaded by migration or at startup. Per
  organization rows (results, queue, assessments) have `organization_id` and
  row-level security.
* **A control has two ids.** An internal stable id (`win.accounts.password-history`)
  that never changes meaning, and a `version`. A change to detection or the
  expected value bumps the version; results record the version they ran.
* **Mappings are their own rows**, belonging to a pack, so removing a pack
  removes its mappings and nothing else. The control library has no column
  for a framework id.
* **Licence class is on every control, mapping, pack and source**, plus a
  separate `review_state` (`none`, `needed`, `cleared` with a reference).
  Seven classes as the requirements ask: `ORIGINAL`, `PUBLIC_DOMAIN`,
  `OPEN_LICENSE`, `ATTRIBUTION_REQUIRED`, `NONCOMMERCIAL`,
  `COMMERCIAL_LICENSE_REQUIRED`, `RESTRICTED`.
* **Customer-licensed packs** are installed at run time into the database,
  scoped to one organization or to the server, never embedded in the image
  and never redistributed (section 10).

### 4. Scans and results

* **Scan planner.** A scan names an organization, a profile or framework, and
  the devices (by site, group or list). The planner collects the controls
  those select, groups them by executor, and creates *one job per device per
  executor kind*, not one per control: the hardening script already checks
  several settings per run, and the `winmod` kind reads per action. It reuses
  the existing job kinds, their limits (four slots on the agent) and their
  signing. The scan is a row; its jobs are normal jobs.
* **No new job kind.** Scans use `hardening` (check mode), `winmod` read
  actions, and the Linux hardening script. Server-side and stored data
  (software inventory, hardware facts, EasyRMM's own settings such as "MFA is
  required") are read by the engine without a job.
* **Per-control results.** The hardening `device_hardening` table holds a
  state per module. The compliance tables hold a result per device and
  *control*, with every scan's results kept (append-only history; see the
  data model). Where the setting ids come from (verified in the code):
  * **Windows:** the check's result already lists each setting by the id in
    `windows-settings.json` (`HardeningSetting.ID`, `WindowsFinding.Settings`,
    `server/internal/jobs/windows_hardening.go`). The ingester maps setting
    ids to control ids through the control's `executor_ref`.
  * **Linux:** the finding has only `Missing`, `Changes` and `Done` lists of
    free text (`HardeningFinding`, `server/internal/jobs/hardening.go`).
    **Slice C0** gives Linux settings ids and a typed per-setting list.
* **Truncated results are never a pass.** The Windows result is limited in
  size; when it is too long the script drops settings that are in place
  (`settingsOmitted = in_place`) and then all settings (`all`)
  (`windows.ps1`, the result-size code). The ingester treats any control
  whose setting is absent from a truncated result as `unknown`, **never
  `in_place`**. The planner then re-runs only the affected modules (one
  module per job, then smaller groups) until the result is complete, and
  marks the scan `partial` if it cannot. A control whose module could not
  complete stays `unknown` and counts as not assessed.
* **State vocabulary** is ADR-0054's (`in_place`, `partly`, `not_in_place`,
  `not_applicable`, `managed_elsewhere`, `not_supported`, `half_applied`,
  `failed`) plus `unknown` and `stale` (older than the organization's
  freshness window, default 30 days). `unknown` and `stale` never count as
  passing, as in the posture feature.
* **Managed elsewhere.** When Group Policy, MDM or another owner decides a
  value, the result says so, names the owner and whether *that* value meets
  the control; the fix queue offers no write (ADR-0054's reader decides).
* **Roll-up** (server-side, from results and scope):
  * per requirement and objective: devices in scope passing or total, worst
    case; a requirement is *met by the scan* only if every in-scope asset
    passes every control mapped as `satisfies_objective`; `unknown`, `stale`
    and `not_supported` give *not assessed*; `not_applicable` everywhere
    gives *not applicable* only with a stated reason;
  * requirements whose class is `organisational`, or whose objectives need
    non-technical evidence, are *not assessed* until an attestation or
    evidence covers them (C5). A scan alone never makes a requirement
    "met". Passing is necessary, not sufficient.
* **Evidence per scan.** Each scan stores a snapshot row (job ids, device
  ids, time, a hash of the result rows) that C5 links as evidence.
* **Scheduling.** Scheduled scans (default weekly, per organization, off
  until the organization enables the module) run through the ADR-0073
  scheduling gate. Both scheduled and hand-started scans and fixes check
  `devscope.Allowed(orgID)` once per request or tick (*decided in review*: a
  new feature must not reach other organizations until phase 6, so the
  hand-started case is gated too).

### 5. Frameworks offered and what a host can verify

Hosts can verify only part of each framework. The console shows, per pack,
how many requirements are *checked by controls*, *partly*, and
*organisational (not assessed)*. The figures below are the research's
estimates and are unverified except where marked.

| Framework | Source of requirement ids | Licence of the data we ship | Pack kind |
|---|---|---|---|
| NIST SP 800-171 r2 | NIST (public domain) | `PUBLIC_DOMAIN`, full text and 171A objectives | framework, full text |
| CMMC 2.0 Level 1 and 2 | 32 CFR 170 (US government) | `PUBLIC_DOMAIN` | framework, full text |
| NIST SP 800-53 r5 | NIST catalogue | `PUBLIC_DOMAIN` | framework, full text, a *view* by related controls |
| NIST CSF 2.0 | NIST | `PUBLIC_DOMAIN` | framework |
| HIPAA Security Rule | 45 CFR 164 (federal regulation); HHS and NIST SP 800-66r2 mappings | `PUBLIC_DOMAIN` (to confirm) | framework; technical safeguards only |
| DISA STIG | DISA ids and CCIs | `PUBLIC_DOMAIN`, ids only | framework, ids and our titles |
| GDPR Art. 5(1)(f) and 32 | the regulation | to confirm (reuse terms unverified) | **indicative** pack, our own mapping |
| SOC 2 TSC | AICPA | text is AICPA's: ids and our titles only | **indicative** pack |
| PCI DSS v4.0.1 | PCI SSC | ids and our titles only; reuse terms unread | pack, later |
| ISO/IEC 27001:2022 Annex A | ISO | numbers only, via NIST's OLIR crosswalk | pack, numbers only |
| Essential Eight, Cyber Essentials | ASD, NCSC | to confirm | packs, later (good host fit) |
| CIS Controls and CIS Benchmarks | CIS | **cross-reference numbers only, in our own words** | `cis-xref` pack, gated (section 10) |

A pack that stores only ids and our own short titles is how every
non-public-domain framework is carried (`text_policy = ids_and_own_titles`).
GDPR and SOC 2 are labelled "indicative mapping by EasyRMM, not an audit
criterion" in the console and every report, because neither has an
authoritative technical checklist.

### 6. The fix queue

Deliverable 4E and the owner's rule: every fix has a warning and explicit
agreement. Per the owner, nothing is check-only for policy reasons; what
remains are *technical* limits, which the console states beside the fix.

**An item** is one failed control on one host. It is created by the scan (or
re-created, never duplicated: unique on host and control while open). It
carries host, control and its version, current and target value, tier,
whether undo exists, warnings, preconditions, whether a restart is needed,
who owns the value if managed elsewhere, and the requirements it would help
(a link, for the user's benefit; never a claim).

**Risk tiers** (research proposal, adopted, *decided in review*):

| Tier | Meaning | Examples | Agreement |
|---|---|---|---|
| T0 | Report only: there is no setting to change (information) | TPM present, Secure Boot state | none; no Apply button |
| T1 | Reversible, no service effect | AutoRun off, WDigest off, SMBv1 off where unused | per-item checkbox with the warning shown on the row |
| T2 | Can break a workflow or a user's access | SMB signing, NTLM level, TLS versions, RDP idle limits, removable-storage deny, UAC, ASR block, SSH timeouts | per-item agreement in a dialog that shows the warning and the affected host |
| T3 | Can lock out access, lose data, or cannot be undone remotely | firewall profile changes, RDP disable, NLA changes, account lockout, disable or rename an account, deny-logon rights, BitLocker enable, FIPS mode, AppLocker or WDAC enforce, LDAP signing, Credential Guard, domain GPO changes | typed confirmation, step-up authentication, preconditions displayed |

**Agreement rules.**

1. An agreement is recorded per item: user, time, the warning text's id and
   hash, the control version, the typed text (T3), the step-up proof (T3),
   and the preconditions displayed. It is stored in `compliance_agreements`
   and written to the audit log.
2. **T1**: several items may be selected; each still gets its own agreement
   row, and the warning of each is visible in its row.
3. **T2**: one control may be applied to several hosts in one dialog that
   lists every host; each host gets its own agreement row (*decided in
   review*, because an MSP cannot click through 200 computers one by one;
   the owner can tighten it).
4. **T3**: one item at a time. The user types the host's name (the typed
   text) after the dialog shows the preconditions and, for account items,
   the exposure scan's named accounts. Step-up authentication as ADR-0055
   defines it (a second factor within the last 5 minutes; *amended
   2026-11-26, decided in review*, from "within 10 minutes"). **Step-up is a
   named prerequisite** (F5's `RequireStepUp`, which ADR-0073 slice 4 attaches): until it ships, T3 fixes and attestations are disabled, not
   offered without it (see the slice order).
5. **No "fix all"** above T1, and no default selection of any item.
6. **Preconditions** are checked on the server before dispatch and again by
   the script: BitLocker enable needs a protector and the recovery key in
   the keystore (the keystore plan, step 19), or the user types that no key
   is kept (data-loss warning); an item that needs a restart reports
   *restart needed* and EasyRMM never restarts; a domain-wide item (LDAP
   signing, domain password policy) needs the `domain-controller` option and
   shows ADR-0054's audit-period advice; Credential Guard or VBS locked in
   firmware is shown as not undoable remotely.
7. **Approvals.** An organization setting `require_approval` (default off,
   per tier, T3 suggested) makes an item wait for a second person with
   `compliance.fix_approve`, who is not the requester. The approver's
   agreement is a second row. This is the "approval workflow" of the
   requirements, optional because the owner's rule is that the administrator
   agrees.
8. **The access guard** ("a fix must not cut our own way in"). Any fix that
   could cut access to the computer or to its agents (RDP, WinRM, a firewall
   profile or rule that the EasyRMM agent, MeshAgent or the patching agent
   need) shows that risk in its warning, is T3 whatever its other
   properties, and **runs a post-apply connectivity check**: after the change
   the server waits for the agent's next check-in (a bounded window set per
   control). If the agent has not reported by then, the script's own timer
   (set before the change, on the computer) **undoes the change
   automatically**, and the item is `failed` with that reason. Because the
   undo is local and timed, it does not depend on the agent being
   reachable. A control that cannot offer this safety net (no timer undo)
   is not offered at all (`apply_supported = false`, manual text only).
9. **Declining** is recorded: an item can be *accepted as a risk* or
   *deferred* with a reason and an expiry; a declined item feeds a draft
   POA&M item in C5. It stays visible; it is never silently hidden.

**Execution.**

* The queue builds a normal hardening job per device (`device.harden`'s
  existing path, one change at a time per device), carrying only the
  control ids the user agreed to. The compliance module never writes
  settings itself and has no script of its own (one undo owner).
* Each change is read back; a value not as intended is put back and the item
  is `failed` (ADR-0054). **A requirement's status is never changed by the
  fix**: the engine queues a single-control re-scan, and only that result
  can move anything. The item then shows `applied and verified` or
  `applied, not verified`.
* **Undo** uses ADR-0054's undo (restore from the backup the apply made).
  An item's undo is offered while the backup exists; a control whose
  `undo_kind` is `none` says so in the warning *before* agreement.
* **Audit and logging.** Created, agreed, approved, dispatched, applied,
  read back, failed, undone and declined are each an audit event
  (`compliance.fix.*`) through the existing hash-chained audit append, with
  organization, user, host, control, version, tier and agreement id. There
  is no second audit chain (*decided in review*; the research proposed one).
  The job result (before and after values, change time) is kept with the
  item.
* **Audit log versus POA&M.** The audit log records what happened; the POA&M
  records what remains.
* **Log collection** (ADR-0060) owns audit-policy values: the audit-policy
  control's fix calls its configure step instead of writing a second copy.
* **Linux** fixes use the Linux hardening script's apply and undo
  (ADR-0051); the queue is the same.

### 7. Where it shows (ADR-0072)

Compliance is a "Compliance" tab. It is hidden, never greyed, when the module
is off for the organization or the user lacks `compliance.view`, and it uses
the existing scope query parameters. Permissions are in section 8.

| Level | What it shows | Source |
|---|---|---|
| **Everything** (`/reports`) | a Compliance table in Reports: one row per organization with selected pack, last scan, controls checked, failing count; links to each organization's tab | stored results; never a job |
| **Organization** (`/organizations/:id`) | **"Compliance" tab**: the frameworks selected, scope (C5), per-pack counts (checked, partly, not assessed), the failing requirements, the fix queue for the organization, scan schedule and the module switch. The CMMC workspace (C5) is a sub-view of this tab | results, roll-ups |
| **Site** (`/sites/:id`) | a **result card** on Overview: pass and fail counts for the site's hosts for the selected packs, link to the filtered organization tab. No separate tab | results |
| **Group** | nothing of its own; the device list filter "Compliance: failing" works on a group's list; a group can be a scope member (C5) | results |
| **Device** (`/devices/:id`) | **"Compliance" inside the Security tab** (ADR-0072/0073): controls by state with the requirements each helps, fix items for this host (the queue filtered to the host), the scan time and staleness, a "Scan now" and "Apply" per item | results, queue |
| **Devices list** | a column and filter "Compliance" (failing count), hidden if the module is off | results |
| **Settings** | server-wide: the pack list (installed packs with licence class and review state, add a customer pack), the build edition, and the CIS cross-reference switch (section 10) | `compliance.admin` |

Alerts: a new alert kind `compliance.fix_failed` and `compliance.scan_stale`
use the existing alert and policy levels. They are automatic behaviour and are
gated by `devscope.Allowed`. Rules from ADR-0072: a site or organization page
never sends a job to draw a card.

### 8. Permissions

New in `server/internal/rbac/rbac.go`, added at the end of the existing lists
(a small additive edit; never reorder):

| Permission | Allows | Step-up |
|---|---|---|
| `compliance.view` | see results, queue, assessments | no |
| `compliance.scan` | start a scan | no |
| `compliance.fix` | agree to and apply T1 and T2 items | no (T2 shows the dialog) |
| `compliance.fix_high` | agree to T3 items | yes |
| `compliance.fix_approve` | second-person approval | yes |
| `compliance.edit` | scope, statements, evidence, POA&M (C5) | no |
| `compliance.attest` | sign an attestation (C5) | yes |
| `compliance.approve` | approve and freeze an assessment (C5) | yes |
| `compliance.export` | export reports, OSCAL, evidence bundles | no |
| `compliance.admin` | packs, edition switches (server-wide) | yes |

Rows marked step-up are **disabled until step-up ships** (ADR-0073 slice 4 or F5): the permission exists but the action is refused. Fix permissions also need `device.harden` on the device. Defaults (*decided in
review*): Organization Administrators hold all but `compliance.admin`;
Technicians hold view, scan and `compliance.fix`; Read-Only holds none
(evidence may hold sensitive configuration). Super administrators hold
`compliance.admin`.

### 9. Wording rules (amending ADR-0054's)

* Results say a control **"meets"**, **"does not meet"** or **"cannot tell"**;
  a requirement is **"checked: all in-scope computers meet"**, **"checked:
  does not meet"** or **"not assessed"**. Never "compliant", "certified",
  "passes CMMC", "CIS compliant", "audit-ready" or "you will pass".
* Every compliance screen and report carries: "Assessment aid. It reports
  what EasyRMM could check on the computers in scope. It is not an
  assessment, an audit, a certification or legal advice."
* CIS: "Cross-reference to CIS recommendation numbers. EasyRMM's checks are
  independently written and are not CIS content. EasyRMM is not CIS
  certified." Never "CIS Level 1".
* The CMMC marks are used descriptively (the program's name, practice ids);
  see the risks appendix on trademarks.
* SPRS is a **range with its basis**, labelled "estimate"; EasyRMM never
  submits to SPRS and never implies it does.

### 10. Commercial builds and the build-time check

The aim is that restricted content cannot be in a commercial image by
accident.

* **Edition.** The server has a build edition, `commercial` (releases) or
  `dev` (everything else), set at build with a linker variable and recorded
  in the image's manifest. There is no runtime switch to change it.
* **Where content lives.** Only `server/internal/compliance/content/` is
  embedded in the server. Every content file is declared in
  `content/manifest.json` with its licence class, source id, review state,
  author, and SHA-256. There is **no** directory for restricted content in
  the repository; `.gitignore` and a lint refuse files outside the manifest.
* **The check** is `cmd/packlint`, run by `make lint`, by CI and by the
  release script:
  1. every embedded file is in the manifest with a matching hash;
  2. in the `commercial` edition, the allowed classes are `ORIGINAL`,
     `PUBLIC_DOMAIN`, `OPEN_LICENSE` and `ATTRIBUTION_REQUIRED`. Any
     `NONCOMMERCIAL`, `COMMERCIAL_LICENSE_REQUIRED` or `RESTRICTED` entry
     fails the build;
  3. any entry with `review_state` of `needed` fails the commercial build
     until it is `cleared` with a reference (a counsel's opinion or a
     membership agreement id) recorded in the manifest;
  4. every `ATTRIBUTION_REQUIRED` and `OPEN_LICENSE` source must appear in
     the generated `NOTICE` file (the check regenerates it and fails on a
     diff);
  5. a content string scan (**a plain string match**, so it is a backstop,
     not the control: the primary gate is the required provenance and licence
     class on every file, with a named author asserting
     `derived_from_content: false`, and a second person's review) fails on a banned marker: "Center for Internet
     Security" or "CIS Benchmark" in a description, rationale or
     remediation text field (the cross-reference number field is exempt),
     a Wazuh header, a GPL header;
  6. **after the build**, the release script reads the manifest *out of the
     built image* and repeats 1 to 3, so a file added by another route is
     caught.
* **Runtime.** The pack loader repeats the class check for any pack, so an
  edition's rule holds even if a pack is installed by hand. In the
  `commercial` edition a customer pack is loaded only as `customer_licensed`
  (below) and never merged with embedded content.
* **The CIS cross-reference pack** is in the repository with `review_state =
  needed`. In a `dev` build it loads. In a `commercial` build it fails step 3
  until the owner records clearance. That is the one switch with the legal
  question behind it (*owner decision 1*).
* **Customer-licensed content.** A customer with their own CIS licence
  (or any licensed benchmark) may install a pack file into their
  installation. It can contain requirement text and mappings only; it cannot
  contain checks or scripts (executable content is only what we ship and
  sign). It is stored per organization (or per server), marked
  `origin = customer`, excluded from every export and OSCAL file by default,
  and never merged into the embedded library. EasyRMM does not assume their
  licence lets us redistribute anything.
* **Official pack signing.** Packs EasyRMM ships are signed with the release
  key; customer packs are unsigned and shown as such.

### 11. Slices

*Amended 2026-11-26 (decided in review, after independent review):* slice C0 added; W2 and step-up made explicit prerequisites; C2 changes the scripts to take setting ids; truncated results are `unknown`; firewall, RDP and NLA fixes are T3 with a post-apply connectivity check and automatic undo; per-scan result history; evidence encrypted at rest; OSCAL pinned.

In order, for parallel builders:

1. **C0** (Linux per-setting ids) first; C1 after C0.
2. C2, C3 and C4 can start from C1's interfaces in parallel; C5 needs C1 and
   C2.
3. **Prerequisites that gate fixes** (they are other slices, not compliance
   work):
   * **ADR-0054 W2** (apply and undo). Today the Windows script refuses any
     mode but `check` (`windows.ps1`, `Read-ErArguments`: "this release has
     check only"). **No fix button ships before W2's first modules**, and
     each fix control ships only with its module's W2 apply and undo.
   * **Step-up** (ADR-0073 slice 4, or F5). T3 fixes, attestations and
     approvals are disabled until it ships.
   * **The keystore** (plan step 19) for BitLocker enable.
   * ADR-0075's collector for C4.
4. C1 and C5 are read-only and can ship without W2 and step-up, except that
   C5's attestations wait for step-up.

Each slice is merged only when the gates in the builder rules pass.
Migration numbers below are reserved for the slices and are renumbered by the
integrator (design placeholder; the brief named none).

#### C0: Linux per-setting ids

*Goal:* the Linux hardening check reports a typed result per setting, as the
Windows check does, so a control can name a setting. This is an additive
change to ADR-0051's script and result; nothing else in compliance starts
before it.

Files:
* `server/internal/jobs/hardening/linux.sh`: each module's check prints its
  settings by id (`ssh-permit-root-login`, `ssh-password-authentication`, ...) with
  state, value and wanted value.
* `server/internal/jobs/hardening.go`: a `Settings []HardeningSetting` list
  on `HardeningFinding` (the Windows type, shared), parsing and validation.
* `server/internal/jobs/hardening/linux-settings.json` (new): the id list
  per module, the counterpart of `windows-settings.json`.
* `web`: the existing Linux hardening panel keeps its text lists; nothing
  new is shown yet.

Tests: a table test per module of the check output to the setting list; the
existing SSH integration harness (`hardening_script_ssh_integration_test.go`)
asserts ids and states; an old script's result without the list still parses
(compatibility); `go vet -tags integration,vm`.

*Built (C0):* `linux-settings.json` lists 106 ids, each starting with its
module (`ssh-x11-forwarding`, `kernel-net-ipv4-tcp-syncookies`,
`permissions-etc-shadow`, `services-telnet`, `audit-rules-sudoers`, ...). The
script's `set_ok` and `set_bad` record a setting beside the text line, and a
result lists `{id, state, value, want}` per setting (`HardeningFinding`
embeds the Windows `WindowsFinding`, so `settings` and `settingsOmitted` are
the Windows fields). States are `in_place`, `not_in_place`, `reported` (built
into the kernel, a Kubernetes node) and `not_applicable`. Where several
things share one line of text (open firewall ports, AppArmor profiles in
complain mode, trusted ranges, container storage excluded from AIDE) one
setting stands for the group. A check that did not run (module not
applicable, sshd missing, auditd not installed) lists no setting for what it
did not read.

*How a mixed fleet reads.* The server embeds the script and sends it with
each job, so a new server never receives a new result from an old script and
an old server never sees `settings`; results already stored have the text
lists only, and the stored JSON and the API only gain an optional field. A
reader that needs a setting by id treats a module whose result has no
`settings` (stored before C0) as `unknown`, never `in_place`, and a setting
absent from a result as `unknown`; the text lists keep working for the
console. When the result is too long the script drops the settings in place
first (`settingsOmitted = in_place`), then all (`all`), as Windows does.

#### C1: the library, packs and scan

*Goal:* the content model, the pack loader with licence checks, the build
check, the first packs, per-control results, and a scan that reuses the
executors. No fixes.

Files:
* `server/migrations/90780_compliance_library.sql` (global tables) and
  `90781_compliance_results.sql` (per-organization tables), goose up and
  down.
* `server/internal/compliance/` : `model.go`, `library/` (control loader,
  embedded content), `packs/` (loader, licence class checks, signature
  check), `scan/` (planner, ingester), `rollup/`, `store.go`.
* `server/internal/compliance/content/` : `manifest.json`, `controls/*.json`
  (the ~140 existing Windows settings expressed as controls, generated from
  `windows-settings.json`; the Linux settings), `packs/nist-800-171r2.json`,
  `cmmc-l1.json`, `cmmc-l2.json`, `nist-800-53r5.json` (the moderate baseline),
  `nist-csf-2.json`, `hipaa-security.json`, `stig-*.json`, `gdpr-indicative.json`,
  `soc2-tsc-indicative.json`, `cis-xref.json` (numbers only).
* `server/cmd/packlint/` : the build check (section 10), and `make` and CI
  wiring.
* `server/internal/httpapi/complianceapi/` : list packs, profiles, start
  scan, read results (hand-written API in the repo's style).
* `server/internal/rbac/rbac.go` : the permissions (additive).
* `server/internal/app/app.go` : wiring (additive).
* `web/src/pages/organizations/CompliancePage.tsx` (counts and results; no
  queue), a device's Compliance panel (read-only), the Settings pack list.

Tests:
* Unit: loader rejects each class in the `commercial` edition; unknown
  control id in a mapping; a `technical` requirement with no control and no
  explicit "no check yet"; control versions; manifest hash mismatch; banned
  marker scan; weights sum to 313 (data check for C5's use, loaded here).
* Table test of the ingester: setting ids to control ids; each state; managed
  elsewhere; stale and unknown.
* Roll-up table tests: one failing in-scope device fails the requirement; an
  out-of-scope failing device does not, and is listed; `unknown` never
  counts as passing; a requirement mapped only as `related` is never
  *checked*.
* Integration (real PostgreSQL, own database name): RLS (an organization
  cannot read another's results; the library is read-only to the app role),
  scan creates the expected jobs and nothing for a `devscope`-disallowed
  organization, migration down.
* `packlint` golden tests with a deliberately restricted fixture pack.
* Web: vitest for the counts, the hidden tab, wording ("compliant" never
  appears: a test greps the rendered strings).

*Built (C1), amended 2026-11-26 (decided in review):* the library, the packs, the scan and the read API are in; the web screens are not (C2 builds
the per-organization results screens; the permissions are added to the web's type list only).

* **Migrations** are `00061_compliance_library.sql` (global tables) and `00062_compliance_results.sql` (per organization), renumbered by the integrator.
  `compliance_controls` gains `apply_ref`, `undo_ref` (the hardening job a fix and its undo would be) and `body_sha256`: a control keeps its meaning
  under its version, and the loader refuses a changed definition that keeps the version. `compliance_org_settings` gains `scan_profile`.
* **The global tables are written by the system scope only** (the pack loader at server start); every scope reads them, and a user's scope
  cannot write one. The data model said "read-only to the app role", but the server runs as one role, so the guard is row-level security as for the
  other tables. `compliance_results_history` is insert-only: a direct delete or update is refused, a delete that follows from deleting a parent is
  allowed, and the retention purge says so with a setting.
* **Pack files** map a requirement to several controls at once (`control_ids`), with the mapping's licence class and provenance in
  `mapping_defaults`. A pack file with any other field (a script, a check) does not parse.
* **Content:** 234 controls (128 Windows, 106 Linux) generated from the scripts' own settings lists by `go run ./server/cmd/genlibrary` (the test
  fails if the files are out of date), each with its check, apply and undo reference and its risk tier (Windows from W2's tiers, Linux by module);
  13 framework packs and the profiles. NIST 800-171 r2 is built here with full text of the 110 requirements. The `satisfies_objective` mappings are
  few (20 requirements) and hand-written; everything else is `related`. Objectives (SP 800-171A) are modelled and loaded but none shipped in C1 (they ship with "compliance-rest", under C5), so
  the mappings are to whole requirements; control references (`compliance_control_refs`) ship empty.
* **Weights are not verified.** The DoD weights in the 800-171 and CMMC Level 2 packs were written from memory of the methodology and total 311, not
  313. The pack says `weights_verified: false`, the test accepts the total only while that is false, and C5 must not compute a SPRS range from them
  until a person checks the published table.
* **Licence rules.** GDPR (`needed`: the regulation's reuse terms are unread) and `cis-xref` (`needed`: the owner decision 1) wait for review, so
  `packlint -edition commercial` fails until each is cleared with a reference. The CIS numbers are the Windows desktop numbering as recalled,
  nine account-policy recommendations, and must be checked against the benchmark version before the pack is cleared. HIPAA is carried as ids and
  our titles (`ids_and_own_titles`), not regulation text. The commercial edition is set with `-X ...compliance.Edition=commercial`
  (the server Dockerfile takes `EDITION`); a commercial build also needs `manifest.sig`, an ed25519 signature of `manifest.json` by the release
  key (`content.ReleasePublicKey`), which the release script is to write. Step 6 of the check (repeating 1 to 3 on the built image) is the release
  script's, and is not built.
* **Scans** use `jobs.CreateHardeningJob` in check mode, one job per platform for all its devices, asking only the modules the profile's controls
  name; without `run` they read what the last checks stored. Results come from `device_hardening`, setting by setting: a setting the check did not
  report, a module stored before C0, a failed check and a result cut short for length are `unknown`. A cut-short module is asked for again once, one
  module per job; if it is still cut short the scan is `partial`. `devscope.Allowed(org)` is checked for hand-started and scheduled scans. A weekly
  schedule (`compliance_org_settings`) needs `compliance.edit` to set, and ticks hourly. The ADR-0073 scheduling gate does not exist yet; the tick
  is the engine's own until it does.
* **Read API:** controls, profiles, packs (with coverage), scans, a framework's roll-up, a device's results, settings, and the loader's report
  (`compliance.admin`). Permissions are as section 8; organization-level reads need the permission at the organization (a site-only assignment
  sees nothing), and no step-up permission has an action yet.

#### C2: results and the fix queue

*Goal:* fixes with agreement. **Needs ADR-0054 W2** (apply and undo) for
every module it fixes, and step-up for T3 (see the slice order). T1 first,
then T2, then T3 one module at a time, each after its machine test;
BitLocker waits for the keystore.

*Script change (new, part of C2).* Today both scripts take **module names**
(`Hardening.Modules` in `hardening.go`; `Read-ErArguments` in `windows.ps1`).
A fix must change **one control**, not a whole module, or the agreement does
not match what runs. C2 extends both scripts to accept **setting ids**
(`--settings id,id` and the Windows equivalent), validated against the
settings file, and signed in the job like the module list. A job carries
either modules (as now) or setting ids (from the queue), never both. Windows
and Linux scripts apply only the listed settings, read each back, and return
the typed per-setting result.

Files:
* `server/migrations/90782_compliance_fix_queue.sql` (items, agreements,
  approvals, declines, org settings).
* `server/internal/compliance/fix/` : `queue.go`, `tier.go` (the tier
  table), `agreement.go` (warning ids, hash, typed text), `dispatch.go`
  (builds the hardening job, calls `modules.Allowed`/`devscope.Allowed`),
  `verify.go` (single-control re-scan), `approval.go`.
* `server/internal/compliance/content/warnings/*.json` (our own warning
  text, versioned, hashed).
* `server/internal/httpapi/complianceapi/fix.go`.
* `server/internal/jobs/hardening.go` : accept a control-id list from the
  queue (additive, at the existing apply entry point).
* Web: the organization's fix queue, the device's item list, the T2 and T3
  dialogs, decline and approval screens, alert kinds.

Tests:
* Unit: tier table has every control; T3 dialog refuses a wrong typed text;
  agreement hash covers the warning version; no bulk path above T1 (an API
  test sends a bulk T2 and T3 request and gets 400); requester cannot
  approve their own item.
* Integration: apply writes an agreement and audit row for each item; step-up
  required for T3 (without it, 403); precondition failure blocks dispatch;
  disallowed organization gets no job; failed read-back marks `failed`;
  fix does not change a requirement status until a re-scan; undo.
* Runner tests on the Windows runner (ADR-0054's matrix) for each module
  added; machine test recorded per T3 module.
* e2e: agree and apply a T1 item, type-confirm a T3 item (Playwright, under
  the e2e lock).

*Built (C2), amended 2026-11-26 (decided in review):* the queue, the agreements, approval, decline, undo, the
per-host and per-organization views and the screens are in. What the code showed, and what is not built:

* **Migration** `00069_compliance_fix_queue.sql` (renumbered by the integrator; not 90782): `compliance_fix_items`,
  `compliance_fix_agreements` (insert-only), `compliance_fix_settings` (the approval tiers) and
  `hardening_setting_results`. The last is new: a job's output is not readable by the server's role (ADR-0063), so
  the run's per-setting report (outcome, before and after values, time) is kept when the run reports, in
  `recordHardening`, and the queue reads it. One item is open per computer and control (a unique index over the
  states that are still in the queue, `not_verified` among them, so a second is not made beside an item whose re-scan
  could not say).
* **Scripts.** The Windows script and job already took setting ids (ADR-0054 W2, W3), so a Windows fix is one job
  naming one setting, never a module. **The Linux script does not**, and changing its 5,500 lines to apply one
  setting is not done here: a Linux control's apply reference names a module, so the queue lists the item with the
  reason and offers **no Apply** (`applyBlocked`; the apply endpoint answers `not_offered`). Linux fixes wait for a
  Linux script that takes setting ids. Until then the Hardening tab applies a module as before.
* **The tier** an item is held to is the library's, raised to the one the hardening job holds the setting to, so the
  agreement shown always covers what the job will demand. A test fails if the two tables disagree.
* **Agreement order.** The agreement row and the audit event are written before the job is made, so no job exists
  that was not agreed to; a job the hardening path refuses puts the item back and is audited
  (`compliance.fix.dispatch_failed`). Several items on one computer in one request make one job. One change at a
  time on a computer (`device_busy`).
* **Step-up** answers 401 `step_up_required`, the console's existing convention (the step-up dialog is keyed on the
  code), not 403. A refused T3 request writes no agreement and makes no job. Approval needs step-up whatever the tier.
* **Fix permissions** also need `device.harden` on the computer, checked before anything is written; a Technician,
  who holds `compliance.fix` but not `device.harden`, sees the queue and may set items aside, but cannot apply.
* **Re-scan.** After an apply the engine runs a single-control scan (`trigger = verify`, `StartVerify`); only its result
  moves the item to `verified` or `not_verified`, and the framework roll-up never reads a verify scan. A guard that
  timed out (the computer undid the change by itself) marks the item `failed`.
* **Where it shows.** The organization's Compliance tab is shown to those who hold `compliance.view` and, where the
  module is off, holds only the switch (the switch lives on the tab, so the tab cannot be hidden by it). The
  computer's Compliance is a tab of its own, hidden where the module is off, not inside Security: that tab is
  Defender's and does not exist on Linux. The site has the result card; the Devices list has the filter
  "Compliance: failing" (so a group's list has it too).
* **Not built here:** the alert kinds `compliance.fix_failed` and `compliance.scan_stale` (the alert registry ties a
  module's kinds to a module list; a later slice), the Reports row, the Devices list column, restricting the site
  card to the selected packs, the typed agreement that lifts a lock-out guard item by item, the Windows runner tests
  and a machine test per T3 module (none was run on a real Windows computer), and BitLocker.
* **The queue's view.** A verified fix stays in the queue for a week, so it can be undone there; after that it is
  history. A fix whose re-scan could not say (`not_verified`) stays until the control meets or it is undone, and can be
  applied again. Reading a scan moves it forward, so the page asks until its scan ends.
* **Automatic behaviour** checked with `devscope.Allowed`: the queue's sync after a scan and on the hourly loop, the
  re-scan after a fix, the guard read, and every apply, undo and approval.

#### C3: about 15 new endpoint checks

*Goal:* the A-class requirements that have no check today, each as a
control with detect, fix and undo, written by us from public documentation.

The 15 (from the research): user-rights assignments and local administrators
(3.1.2, 3.1.5), legal notice (3.1.9), inactivity lock (3.1.10), RDP idle and
disconnect limits (3.1.11, 3.13.9), removable-storage policy (3.1.21, 3.8.7),
time source and synchronisation (3.3.7), who holds audit and security-log
rights (3.3.9), AppLocker or WDAC (3.4.8, audit-mode generation first),
installed software against an allow-list (3.4.9, from the inventory),
credential feedback (3.5.11), FIPS mode (3.13.11), mobile code and Office
macro policy (3.13.13), plus Linux equivalents for SSH session limits and
account lockout.

Files:
* `server/internal/jobs/hardening/windows-settings.json` and `windows.ps1`:
  new modules (additive), their undo.
* `server/internal/jobs/hardening/linux.sh`: Linux equivalents.
* `server/internal/compliance/content/controls/…` and the 800-171 mapping
  additions.
* `server/internal/jobs/hardening/controls/` : cites for the new settings.

Tests: the persistence test and runner tests per module (write, read back,
undo, restart-pending, managed-elsewhere); Linux tests in the existing SSH
integration harness; a static test that every new setting has a control, a
tier and a warning; STIG-id-in-release check as ADR-0054.

*Amended 2026-11-26 (decided in review, C3 built):*

* The checks are seven new Windows modules (`session`, `removable`,
  `mobile-code`, `rights`, `time`, `app-control`, `office`), two settings in
  `rdp` and, on Linux, `ssh-max-sessions` and a new report-only module
  `lockout`. The `session`, `removable`, `mobile-code` and `rdp` registry
  settings have apply and undo through W2's existing registry store; FIPS
  mode is T3. The user rights, local administrators, time, application
  control and Office checks only report (T0), as does the legal notice,
  whose text only a person can write.
* Account lockout and application control have no fix: a wrong change to the
  sign-in stack or to an enforced policy can lock everyone out. Audit-mode
  policy generation is not built.
* **Installed software against an allow-list (3.4.9) is not in C3.** It
  reads the inventory on the server, so it needs the `server` executor, which
  the scan does not have yet (C1 evaluates `hardening` controls only). It
  waits for that executor.
* Linux time (3.3.7) is already covered by `linux.time.*`, and SSH idle
  limits by `ssh-client-alive-*`, which C3 maps to 3.1.11 and 3.13.9.
* The new settings carry no STIG citation: the rules were not checked against
  the STIG data files, so none is claimed. Each mapping is EasyRMM's own and
  names only 800-171 and CMMC requirement numbers already in the packs.
* A scan that asks for many modules names the job by their number: a job's
  name holds 200 characters.

#### C4: domain controller checks

*Goal:* checks that read the directory, not the member computer. Depends on
ADR-0075's collector (reuse it, do not add one) and on the domain-controller
option.

Controls: Default Domain Policy password and lockout; LDAP signing and
channel binding; Kerberos encryption types and RC4; `krbtgt` age; DSRM;
Print Spooler on DCs; SMB signing required; membership of Domain, Schema and
Enterprise Admins and Administrators; stale and password-never-expires
accounts; AD audit subcategories; time hierarchy via the PDC emulator;
SYSVOL and AD backup recency; replication health. File servers: shares and
permissions on shares, SMB encryption, shadow copies, data-volume BitLocker.

Files: `server/internal/compliance/content/controls/ad-*.json`,
winmod read actions in ADR-0075's catalogue (names agreed with that
ADR; no write action here that ADR-0075 does not own), the domain
tier-3 items (fix through a Group Policy object only with the option and
typed agreement), `server/internal/compliance/scan` (a `domain_controller`
scope).

Tests: the Proxmox domain-controller VM scenario of ADR-0073's test plan;
every item that edits a GPO is in the T3 table; protected-account guard
(ADR-0073) is honoured by every fix; read-only controls pass the
`winmod` lint.

*Amended 2026-11-26 (decided in review, C4 built):*

* **How the checks read the directory.** The scan ingests only the results
  of the hardening check (C1), and ADR-0075's collector is a `winmod` action
  that needs a chosen controller and an optional credential, so a scan cannot
  run it. C4 is therefore one new Windows hardening module, `dc`, that runs
  on the domain controller and reads its own directory through ADSI (the
  .NET `DirectorySearcher`, so no Active Directory module is needed), the
  registry, the services and repadmin. The module's settings carry
  `only.roles: ["domain_controller"]`: on any other role they are not
  applicable, and where Windows did not report the role they are unknown.
  ADR-0075's own reads (`health_read`, `privileged_members`) stay what the
  Active Directory page shows; a scan that reads through a chosen controller
  needs the `winmod` executor in the scan, which is not built.
* **Built (21 controls, all T0, none with a fix):** LDAP signing and channel
  binding; Kerberos encryption types by policy and the KDC default (RC4 and
  DES off); `krbtgt` password age; DSRM logon behaviour; the Default Domain
  Policy's password length, complexity, history and lockout threshold and
  duration; direct members of Domain Admins, Enterprise Admins, Schema
  Admins and the domain Administrators group (counts); enabled accounts
  without a sign-in for 90 days and with a password that never expires
  (counts); the time hierarchy against the PDC emulator; replication health;
  SYSVOL and NETLOGON and their replication service; the directory's backup
  recency. A `win-domain-controller` profile names them and the existing
  checks that bear on a controller (Print Spooler, SMB signing required, the
  audit subcategories). The 800-171 and CMMC mappings are `related`.
* **Not in C4:** fixes for any of them (a change to a domain's policy can
  lock out every computer and person, and ADR-0073's protected-account guard
  and the typed agreement for a GPO belong to the slice that writes); the
  file-server checks (shares and their permissions, SMB encryption, shadow
  copies, data-volume BitLocker), which are not about a domain controller and
  need the server-role detection of ADR-0076 in the scan.
* **Thresholds are EasyRMM's own** (14 characters, 24 passwords, 1 to 10
  failed attempts, 15 minutes, 180 days for `krbtgt`, 90 days without a
  sign-in, 7 days for the backup). No CIS or STIG number or text is claimed.
  The repadmin `/showbackup` form was written from documentation and has not
  been recorded on a real controller.
* **Privacy.** Results hold counts, ages and settings, never the name of an
  account, a group member or a controller.

#### C5: CMMC SSP, POA&M, evidence, OSCAL export, SPRS range

*Goal:* the assessment workspace, as our own build modelled on the ideas of
Open-CMMC (coverage by who delivers each requirement) and Kell Engineering's
stack and similar; nothing copied (licences in the appendix).

Files:
* `server/migrations/90783_compliance_assessment.sql` (assessments, scope,
  implementations, objective results, evidence, links, attestations,
  POA&M items and milestones, documents, sections, score snapshots).
* `server/internal/compliance/assess/` : `workflow.go` (draft, in review,
  approved, archived; copy-on-write freeze), `rollup.go` (scan to objective
  determination, rule in section 12), `sprs.go` (weights, range, gate),
  `poam.go` (eligibility), `ssp.go` (templates, generated sections),
  `evidence.go` (envelope-encrypted blobs, 64 MiB cap, SHA-256, never
  deleted, superseded, download audit; see *Evidence storage*), `oscal/` (export), `export/` (CSV, ZIP bundle, PDF).
* `server/internal/compliance/content/templates/` : SSP, POA&M, policy and
  procedure skeletons, **in our own wording**. There is **no DoD template** for
  an SSP or a POA&M (research, "DoD POA&M spreadsheet template ... not
  located"), so the fields follow the NIST OSCAL SSP and POA&M models and
  the CMMC Assessment Guide. Where CC BY 4.0 skeletons are reused, attribution
  is kept (*decided in review*).
* `server/internal/httpapi/complianceapi/assess.go`.
* Web: the CMMC workspace (scope editor, per-requirement view with
  objectives, statements, evidence attach, attestation, POA&M board, SSP
  editor, exports).

Tests: SPRS weights sum to 313 and the table matches the DoD methodology
(a fixture of the published weights, our own transcription, reviewed against
the PDF); range logic (lower bound with unassessed failing, upper bound with
unassessed passing; a number only when equal); the L2 conditional gate (at
least 88 and no POA&M item above 1 point, with the 3.13.11 exception, the
six practices barred from a POA&M, 180 days); freeze (approved records
cannot change); attestation requires step-up and a statement and expires;
evidence immutability and hash; OSCAL output validates against NIST's
published schema in CI (the schema is fetched at a pinned version and
checksum, or vendored as public-domain data); RLS across organizations;
audit event per state change; export hash recorded.

*Amended 2026-11-26 (decided in review, C5 as built):*

* **SPRS weights verified.** The weights were checked, requirement by requirement, against
  *NIST SP 800-171 DoD Assessment Methodology, Version 1.2.1* (June 24, 2020), Annex A, retrieved
  as a PDF (SHA-256 `9efdc8b0...6fae5`, recorded in `content/sources.json`) and read with
  `pdftotext`. One value was wrong: **3.7.5 is 5, not 3**; the total is now 313. 3.12.4 has no
  value in the methodology (NA) and is stored as 0. 3.5.3 and 3.13.11 are 5 with a partial case of
  3 (`flags.partial_points`). The fixture
  `server/internal/compliance/packs/testdata/dod-sprs-weights-v1.2.1.json` is EasyRMM's own
  transcription of the numbers (no wording), cross-checked against the PDF's lists of five- and
  three-point requirements; the pack tests compare both packs against it. Both packs are now
  `weights_verified`.
* **32 CFR 170.21 re-read.** The paragraph was read from the eCFR (the version in force on
  2025-01-01) and the ADR's reading stands: score divided by 110 of at least 0.8 (88), no item above
  one point except 3.13.11 when encryption is employed but not FIPS-validated (3 points), the six
  requirements barred, closeout within 180 days. It adds that Level 1 has no plan of action at all
  (a Level 1 practice count is kept: `l1_count`).
* **Evidence keys use `secrets.Sealer`, not the ADR-0081 keystore.** The keystore is an opt-in
  separate daemon; evidence must work on every deployment, and this section's text (wrap with the
  Sealer; "if the keystore lands, wrapping moves to it") is followed as written. Moving the wrapping
  to the keystore's `service` purpose later changes `dataKey` only.
* **Objectives.** `compliance_objectives` held none in C5 (the 171A objectives shipped later, "compliance-rest", below; they were not in
  the packs), so a requirement has one whole-requirement objective (`obj_id` `*`). The workspace,
  the roll-up and the tables already work per objective. A scan alone never makes a requirement that
  is not wholly technical met, even with one objective.
* **Not built in C5** (the catalog, profile and assessment-results came with compliance-rest, below). The SSP and POA&M export reference the Revision 2 publication
  (`import-profile`) and name controls `sp800-171r2_<number>`. The retention purge action (the
  trigger allows only a purge that says so). Group scope entries are accepted by the API but the
  console edits computers only. Evidence data-key rotation, as stated above.
* **Added to the data model.** `compliance_implementations.partial` (the two partial-credit cases),
  `compliance_objective_results.attestation_id` and `.note`, `compliance_evidence.file_name`,
  `compliance_poam_items.basis`, `compliance_documents.UNIQUE (assessment_id, kind, template_id)`,
  `compliance_document_sections.section_id`. The freeze is a set of triggers (an approved or
  archived assessment and everything under it cannot change; only approved to archived is allowed),
  and evidence and attestations are immutable by trigger.
* **OSCAL validation.** NIST's OSCAL 1.1.2 (now 1.2.3, below) SSP and POA&M JSON schemas are vendored unchanged under
  `assess/oscal/testdata` at pinned SHA-256s; a Go test validates exports against them (the validator
  needs the draft-07 plain-name ids turned into anchors, done in the test, not in the file). A POA&M
  with no items cannot be valid OSCAL (the schema needs one), so that export is refused and the ZIP
  leaves the file out.

*Built (compliance-rest, 2026-12-03):* the packs, the 800-171A objectives, the OSCAL catalog, the
retention purge and the shared score that the sections above left open. What is still not built is
listed last.

* **Framework packs.** `nist-800-53r5` carries the 177 base controls of NIST's moderate baseline
  (SP 800-53B; the list is read from NIST's OSCAL profile of catalog 5.2.0, whose commit and SHA-256
  the pack records), with NIST's titles. `nist-csf-2` carries the 106 subcategories of CSF 2.0 with
  EasyRMM's own short titles. `soc2-tsc-indicative` carries 38 criteria of the security (CC1 to CC9),
  availability (A1) and confidentiality (C1) series by number with EasyRMM's own short wording, and
  nothing of AICPA's text; it is `review_state: needed`, so `packlint -edition commercial` fails it
  like GDPR and the CIS cross-reference until it is cleared, and the console does not offer a framework
  whose review is pending. In all three a mapping is `related` only and means that settings on the
  computer bear on the item. A requirement with no real mapping is `organisational`, or `technical` with
  `no_check_yet` where a computer could be checked but no check exists (hardware and software
  inventory, vulnerability scanning). No mapping is made to give an item a score.
* **Objectives.** The 297 assessment objectives of SP 800-171A (June 2018; NIST withdrew it in 2024
  for 171A Revision 3, which assesses 171 Revision 3; Revision 2 and CMMC still use these) are in the
  `nist-800-171r2` and `cmmc-l2` packs, read from NIST's PDF by `scripts/compliance/extract-171a.py`
  at a pinned SHA-256. 87 requirements have a lettered list; the other 23 have one unlettered
  objective and keep the whole-requirement objective. A control now decides the objective it directly
  shows (for example 3.1.8[b], the lockout policy is implemented) and nothing else of the requirement;
  mappings that are evidence for an objective but do not show it by themselves are `evidence_for`.
  `packlint` refuses a scan-decided mapping to a requirement that has objectives but names none,
  because the roll-up would ignore it. **Upgrade note:** a draft assessment that already recorded a
  determination for the whole of one of those 87 requirements (objective `*`) has that determination
  ignored: the requirement now needs a determination per objective.
* **OSCAL** is pinned at **1.2.3** (the release of 2026-08-07; it was 1.1.2). The SSP, the POA&M and
  the new catalog validate in tests against NIST's 1.2.3 schemas, vendored unchanged. The catalog
  export (`GET .../compliance/frameworks/{key}/oscal-catalog`, permission `compliance.export`,
  audited with the file's SHA-256) writes any framework of public-domain content that EasyRMM ships:
  groups by family or category, controls with NIST's text where the framework carries it, and the
  objectives as parts. Control ids for 800-171 r2 are the `sp800-171r2_<number>` the SSP and POA&M
  already use. Frameworks that are EasyRMM's own indicative view or wait for review are refused. The
  generated Revision 2 *profile* was not built here (see *compliance-rest, part 2* below); the SSP still refers to Revision 2 by its publication.
* **Retention.** `compliance_org_settings.retention_years` (1 to 50, default 6, as in section 11) is
  set in the Compliance tab. Nothing is purged by itself. A person who holds `compliance.approve`
  sees what is older than the period, and removes it with a fresh step-up
  (`POST .../compliance/retention/purge`). It removes old result history that is not the latest result
  of its control on its computer, and evidence that is superseded or expired, collected before the
  cutoff, and tied to no assessment created inside the period (and not what a kept item was
  superseded by). Assessments, attestations and audit rows are never purged by it. The purge is the
  only transaction that sets `easyrmm.compliance_purge`, and it writes `compliance.retention_purge`
  with its counts. The CMMC rule's own retention period is still unverified (owner decision 2).
* **The shared score.** The org, site and computer summaries and a framework's roll-up carry the
  ADR-0082 score (`rollup.ScoreOf`, one function) over the stored results, with every control
  weighing 1, and the console shows it in the same badge and words as the Devices page.
* **Not built.** *Signing of packs.* This ADR says how a pack is verified (an ed25519 signature of
  `manifest.json` by the release key, checked at load; built and tested) but not who holds the key, how
  the release script signs, or what customer-supplied packs show beyond "unsigned"; code signing is on
  hold by the owner's decision, so `manifest.sig` is still not written. A catalog and profile for SOC 2 are
  out of scope: its criteria are AICPA's.

*Built (compliance-rest, part 2, 2026-12-03):* the OSCAL profile, OSCAL assessment-results and the handling
of the old whole-requirement determinations.

* **OSCAL profile.** `GET .../compliance/frameworks/{key}/oscal-profile` (permission `compliance.export`,
  audited with the SHA-256, the same frameworks as the catalog; the console offers it for `nist-800-171r2`,
  `cmmc-l2` and `cmmc-l1`) writes a profile that imports the framework's own catalog file
  (`<key>-<version>.catalog.oscal.json`, the name the catalog export uses) and includes every requirement
  by id. NIST publishes an OSCAL catalog for 800-171 Revision 3 only, so the generated catalog is the
  profile's source for Revision 2 and for CMMC. Where the pack marks level 1 (CMMC), a `modify` step adds a
  `level` property of 1 or 2 to each control. Validated in tests against NIST's 1.2.3 profile schema.
* **OSCAL assessment-results.** The export format `oscal-results` of an assessment writes one result with a
  finding for each objective that has a determination: target type `objective-id` with the catalog's
  objective id (`sp800-171r2_3.1.8_obj.b`), or `statement-id` for a requirement whose objectives are not
  loaded; `met` is satisfied, `not_met` is not satisfied, `not_applicable` is satisfied with the reason
  "other" and a remark. An objective with no determination has no finding (OSCAL has no "unknown"); the
  remarks count them. `import-ap` is required by the schema and EasyRMM writes no assessment plan, so it
  names a file that is not produced and says so. Validated against NIST's 1.2.3 assessment-results schema,
  vendored unchanged like the other four.
* **Old whole-requirement determinations.** A requirement that now has objectives and has a person's
  determination (not a scan's) recorded under objective `*` is returned by the requirements list as
  `needsObjectives` (with `wholeDetermination`) while any of its objectives has no row of its own, on a
  draft only. `POST .../requirements/{req}/copy-whole-determination` (permission `compliance.edit`) copies
  that determination to each objective without one, keeping source, method and attestation (so an
  attestation's end date still applies), noting in each that it was copied, and writes
  `compliance.objective.copy_whole` to the audit log. It never overwrites an objective's own determination.
  The old `*` row stays, so nothing is lost. No migration.
* **Still not built.** Signing of packs (above).

### Evidence storage

*Amended 2026-11-26 (decided in review):* evidence is **encrypted at rest**.
ADR-0066's plain `bytea` pattern is not used for compliance evidence,
because it may hold CUI.

* **What exists and is reused.** `server/internal/secrets` (`Sealer`)
  already seals small values with AES-256-GCM under a master key carrying a
  key id, supports rotation (`NeedsReseal`), takes associated data, and
  derives keys (`DeriveKeys`). Evidence reuses it as the **key-wrapping
  layer**. The `Sealer` is for small secrets, so it is not used to seal a
  64 MiB body directly.
* **Envelope encryption.**
  * Each organization has one **data key** (32 random bytes) in
    `compliance_org_keys`, **wrapped** by `Sealer.Seal` with associated data
    `easyrmm:compliance:dek:<organization_id>`; created on first use,
    never stored in clear.
  * Each evidence file is encrypted with **AES-256-GCM** under that data key
    with a fresh 96-bit nonce per file and associated data
    `easyrmm:compliance:evidence:<organization_id>:<evidence_id>`, so a
    blob cannot be moved to another organization or row. The ciphertext
    and nonce are stored (`body`, `nonce`, `key_id`).
  * The SHA-256 recorded is of the **plaintext**, computed before
    encryption, and is checked on every download.
  * Rotation: when the server master key rotates, only the wrapped data
    keys are re-sealed (`NeedsReseal`); blobs are untouched. A data-key
    rotation (new `key_id`) re-encrypts in the background and is a later
    task, not in C5.
  * The 64 MiB cap stays (with `http.MaxBytesReader`, ADR-0066's pattern).
    The body is held in the database so backups contain it, as ADR-0066
    does, now as ciphertext. **A backup that holds the evidence also holds
    the wrapped keys, and the master key is kept apart** (the existing
    backup guide's rule for `EASYRMM_SECRET_KEY`).
  * If the plan's keystore (step 19) lands, wrapping moves to it; until
    then this depends only on what `secrets` already provides.
* **Access.** Per-organization RBAC: reading or downloading needs
  `compliance.view` for that organization (a user of another organization
  gets 404, and the row-level policy agrees); upload needs
  `compliance.edit`. **Every download and every upload writes an audit row**
  (`compliance.evidence.download`, `.upload`): user, organization, evidence
  id, hash, time, source address.
* **Retention.** Evidence is never deleted, only superseded; a retention
  period, **default 6 years, configurable per organization**
  (`compliance_org_settings.retention_years`), decides when a superseded
  or expired item may be purged by an administrator action that is itself
  audited. **Pending owner confirmation** (owner decision 2); the CMMC
  rule's own period was not verified. *Built 2026-12-03, see C5, "compliance-rest".*

### 12. The CMMC workspace (C5 in outline)

The data model is in the appendix. The rules the code follows:

* **Scope is recorded, not inferred.** Per assessment, devices and groups are
  tagged CUI asset, security protection asset, contractor risk managed asset,
  specialized asset or out of scope. Out-of-scope devices are listed on the
  report, never dropped silently. (The scoping categories' exact wording is
  unverified; the table's labels are ours.)
* **Scan to objective**: all in-scope assets pass the objective's mapped
  controls gives *met by scan*; any `not_in_place` or `failed` gives *not
  met*; `unknown`, `stale`, `not_supported` gives *not assessed*. A
  requirement is *met* only when every objective is met, by scan, attestation
  or upload alike. Automatic determinations never go beyond objective level
  for a requirement with a non-technical objective.
* **Attestation** is evidence, never a scan result: a named person states
  "implemented", with scope, text, date and expiry (default one year),
  signed with step-up.
* **Responsibility**: customer, MSP, inherited or shared, with an owner per
  requirement (EasyRMM's own contribution is one such owner).
* **POA&M**: a failing requirement creates a draft item with the failing
  hosts, the fix-queue items, the weight and the 180-day clock; the owner
  confirms. Eligibility follows 32 CFR 170.21 as the research read it (**the exact
  paragraph text should be re-read when C5 starts**): at most one point per
  item (single exception: 3.13.11 where encryption is used but not
  FIPS-validated), closeout within 180 days, and **these may never be on a
  POA&M**: 3.1.20 (external connections), 3.1.22 (publicly accessible
  content), 3.12.4 (the SSP), 3.10.3 (visitors), 3.10.4 (physical access
  logs) and 3.10.5 (physical access devices). The six are data
  (`flags.poam_barred`) and a test.
* **SPRS**: start at 110, subtract the weights of requirements that are not
  met (the DoD methodology's 5, 3 and 1 point values and the two partial
  credit cases). Show *score if unassessed fail* and *score if unassessed
  pass*; show a single number only when they are equal. Never post to SPRS.
* **Assessment freeze.** Approval freezes the record; a later scan opens a
  new draft.
* **OSCAL** (system security plan, assessment results, POA&M).
  * **Catalogue:** NIST publishes an OSCAL catalogue only for 800-171 r3.
    The r2 catalogue and profile are **generated by us** from NIST's r2
    publication and its 171A objectives XLSX/CSV (public domain), by a
    checked-in generator that records the source checksums
    (like `controls/extract`).
  * **Validation:** the generated catalogue, and every exported SSP,
    assessment-results and POA&M file, is validated in CI against NIST's
    **OSCAL JSON schema** for the pinned version, with the schema file
    vendored at a pinned checksum (public domain).
  * **Pinned version:** OSCAL **1.2.3** (`oscal.Version`; it was 1.1.2
    until 2026-12-03, when it was moved to the current release by this
    amendment; it changes only by an ADR amendment).
* **Evidence may hold CUI.** Per organization access control only, no
  cross-organization aggregates without `compliance.view` at the root. The
  appendix lists the external-service-provider question as a risk for
  counsel, not as settled.

### 13. Amendments to ADR-0054

*Amended 2026-11-26 (decided in review, at the owner's direction of
2026-11-24):*

1. **Basis, wording.** ADR-0054 says the console never says "compliant",
   "CIS Level 1", "STIG compliant" or "CMMC", and makes no claim about CIS.
   That is replaced by section 9 above: the console may name frameworks and
   show *meets* and *does not meet* for what it can check, with the
   assessment-aid disclaimer. It still never says "compliant", "certified"
   or "CIS certified", and it makes no claim about any CIS certification.
   CIS numbers appear only as cross-references, only when the pack's review
   gate (section 10) allows, and never with CIS wording.
2. **Basis, CIS content.** ADR-0054's "No CIS numbers, titles or text"
   becomes: no CIS titles, descriptions, rationale, remediation or values as
   content; cross-reference numbers only, in our own checks, behind the gate.
   Nothing from Wazuh, ever.
3. **Lock-out guards.** The guards stay as the **defaults**. A *typed
   agreement* may lift these, item by item (the owner's rule): the firewall
   two-step and its block rules, NLA before the RDP test, the lockout
   exposure option, deny-logon rights, disabling or renaming an account,
   NTLM on a domain controller (still with the `domain-controller` option),
   removing the built-in Administrator's network rights without 30 days of
   evidence. The agreement dialog names the guard being lifted.
4. **What stays, because it is technical, not policy:** a value is read back
   after writing, and put back if wrong; restarts are reported, never
   performed; one change at a time on a device; the EasyRMM agent, MeshAgent
   and EasyPatch agent services are never stopped, disabled or blocked, and
   no control that would cut their outbound connection exists in the library
   (an undo depends on the agent, so this cannot be recovered remotely;
   *decided in review*, the owner can overturn). Credential Guard or VBS
   locked in firmware is reported as not undoable.

## Tests (whole feature)

* A hostile-content test: a pack that claims `ORIGINAL` but contains a
  banned marker fails the loader.
* A test that nothing under `content/` is imported by `agent/` (packs are
  server data).
* Wording test: no UI string or report template contains "compliant" except
  in a negation fixture.
* `devscope`: a test that no code path in `compliance` dispatches a job or
  evaluates an alert without `devscope.Allowed(orgID)` (a catalogue lint, as
  in ADR-0073).
* Coverage floors set per package in `check-coverage.sh` once each slice
  lands.

## Organization scope

Every automatic behaviour here (scheduled scans, hand-started scans, fixes,
alerts, default policies) checks `devscope.Allowed(orgID)` once per tick or
request, through the ADR-0073 framework gate where that exists and
`devscope.Allowed` directly until it does. The guard has landed
(`server/internal/devscope`).

## Consequences

* One check serves many frameworks; adding a framework adds a pack, not
  code.
* The product can ship commercially because the embedded content is
  independently written or public domain, and the build refuses anything
  else. The cost is writing and maintaining our own checks, titles and
  warnings; the CIS recommendation list is not a shortcut.
* The CIS cross-references remain a legal question until counsel or CIS
  answers; the build gate makes that visible.
* Fixes are the product's most dangerous feature. Tiers, agreement, undo and
  audit are the defence, and T3 modules each need a machine test before they
  ship.
* GDPR, SOC 2 and PCI results are indicative; the console says so.
* Evidence uploads grow the database and its backups (ADR-0066's pattern).
* The assessment workspace may put EasyRMM inside a customer's CMMC boundary;
  that is a risk for counsel, not decided here.

## Owner decisions

Only these are open. Everything else above is decided in review.

1. **CIS cross-references in commercial releases.** Choose one: (a) ship the
   `cis-xref` pack only after counsel's written opinion or a CIS membership
   agreement is recorded as clearance; (b) buy CIS SecureSuite Product Vendor
   membership and certification, which allows CIS wording and the claim; (c)
   leave the pack out of commercial builds and keep it in `dev`. The engine
   works with any. The owner has said to include them; this is who clears
   them and what evidence counts.
2. **Retention of compliance records** (assessments, attestations, evidence,
   the audit rows): the design defaults to **6 years, configurable per
   organization, pending owner confirmation**. The CMMC rule's retention
   period was not verified.

Not owner questions (stated so they are not asked again): the Elastic
License 2.0 project is ideas only and nothing is reused; CC BY 4.0 skeleton
templates may be used with attribution (decided in review); step-up
authentication is a scheduling dependency (slice order), not a decision.

## References

* [Requirements, 2026-11-24](../requirements/2026-11-24-compliance-engine.md).
* Research: `/var/tmp/easyrmm-research-2026-11-24/cmmc-research.md`
  (CMMC, NIST 800-171, CIS, Wazuh, SCF, and the six linked projects).
* `server/internal/jobs/hardening/` (script, settings file, `controls/`),
  `server/internal/jobs/hardening.go`, `server/migrations/00027_hardening.sql`,
  `server/internal/devscope/devscope.go`, `server/internal/rbac/rbac.go`.
* Appendices: [data model](../compliance/data-model.md),
  [examples](../compliance/examples.md),
  [licensing and legal](../compliance/licensing-and-legal.md).

*Built (feat/compliance-frameworks, 2026-12-03):* four more indicative packs, written like `soc2-tsc-indicative`:
`pci-dss-4-indicative` (63 requirements, numbers 1.1 to 12.10), `iso-27001-2022-indicative` (the 93 Annex A
controls), `essential-eight-indicative` (the 8 strategies, maturity levels not scored) and
`cyber-essentials-indicative` (5 themes, 22 items). Each holds numbers and EasyRMM's own short titles, no
standard text; each is `review_state: needed` with its source recorded, so a commercial build refuses it
until the review is cleared. Mappings reuse existing controls and are `related` only. Network-device
baselines are out of scope (decided 2026-12-03: this project does nothing with network devices).

*Built (compliance-rest, part 3, 2026-12-04, decided in review):* what the C2 notes called "not built here", the winmod
executor, typed lifting of a lock-out guard, the OSCAL assessment plan and the signing writer.

* **The site card, the Devices list and the Reports row count the selected packs.** `compliance.SelectedSQL` (one condition,
  used by the org, site and computer summaries, the Devices list's column and its "failing" filter, and the Compliance
  report) keeps a result when its control is held by a pack the organization selected, mapped by a selected framework
  or cross-reference pack, or listed by a selected pack's profile. An organization that selected no pack is not limited, so
  an earlier scan's result is not hidden by a missing choice. The **Compliance report** (`GET /reports/compliance`,
  needs `compliance.view`) has one row per computer: results, meet, do not meet, cannot tell, too old to count, the shared
  score and the newest result. The Devices list and a group's page have a **Compliance** column (not meeting, or meets, and
  when read) beside the Defender and backup columns (ADR-0074, ADR-0077).
* **A typed agreement lifts a lock-out guard item by item.** The guards stay the default. An item of a Windows computer
  lists the guards that apply to its setting (`guards`): the firewall two-step (`ports_checked`, firewall settings), the
  account lockout exposure guard (`lockout_exposed`, account settings) and the domain controller refusal (`domain_controller`,
  on a computer with the Active Directory role). The apply request names, for an item, the guards it lifts (`lifts`); each
  needs the computer's name typed whatever the tier, one computer at a time, and items of one computer that share a
  module lift the same guards because the script's switch is the module's. Each lift is a switch the hardening job
  already has, so no script changed. It is kept on the item (`lifted_guards`, so an approval carries it and an undo of a
  domain controller fix is made with the switch the script's undo accepts), on the agreement row, and in the audit events
  `compliance.fix.agreed` and `compliance.fix.dispatched`. Guards that are not switches of the script (deny-logon rights,
  disabling or renaming an account, the 30 days of evidence for the built-in Administrator) are still not liftable here:
  the script does not have the switch.
* **The winmod executor.** A control with `executor: "winmod"` has the reference `{module, action, path, op, want}`: the scan
  reads the result the module stored for that action (`windows_module_snapshots`) and judges one fact (`eq`, `lte`, `gte`,
  or `check_ok` for a module's own finding: ok and not applicable are in place, warning is partly, critical is not in
  place; a path that leads nowhere is unknown). It is read for the controller the Active Directory module chose for each
  domain (ADR-0075, section 3; `activedirectory.Service.Chosen`), and only when that controller is among the scan's
  computers. The scan starts no module job: the module's own schedule keeps the result fresh, the result carries the
  time the module read it, and the organization's freshness window makes it stale. A module that has not read yet is
  unknown. The library has two such controls, `win.ad.fsmo-roles` and `win.ad.services-running`, in the
  `win-domain-controller` profile; the others of C4 are read by the hardening module `dc` on the controller. **Still not
  built:** a fix for any domain controller control (a change to a domain's policy needs a winmod write action under this
  queue's agreement and the protected-account guard of ADR-0073) and the BitLocker fix (the BitLocker action keeps its own
  flow, with the escrow, on the computer's page).
* **OSCAL assessment plan.** The export format `oscal-ap` writes the plan the results' `import-ap` names: the
  requirements as reviewed controls, the scope grouped by category as assessment subjects, and one task. It imports
  `ssp.oscal.json`. Validated against NIST's 1.2.3 assessment-plan schema, vendored unchanged. The bundle now holds
  `assessment-plan.oscal.json` and `assessment-results.oscal.json` beside the system security plan, so each import resolves.
* **Signing of packs.** `packlint -genkey -key-file k` makes a key (written 0600, never over a file), `packlint -sign
  -key-file k` (or `EASYRMM_PACK_SIGNING_KEY`) checks the content for the edition and writes `manifest.sig`, and `packlint
  -verify -pubkey hex` checks it. The source tree carries an empty `manifest.sig`, which the loader reads as unsigned, so the
  release build writes the signature there before it compiles. Who holds the key and when the release script signs is
  still the owner's decision (code signing is on hold).
* **Packs itemised.** The ISO/IEC 27001 pack lists the management system clauses 4.1 to 10.2 by number with EasyRMM's own short
  titles (30, all organisational); the Essential Eight pack has the three maturity level targets of each strategy (24,
  all organisational: which level an organisation reaches is for an assessor). **PCI DSS sub-requirements are not
  itemised:** the numbers of about 250 sub-requirements are not in a source this repository holds, and the pack's licence
  review is open, so listing them from memory would put unchecked numbers in front of an assessor.

*Amended 2026-12-04 (decided in review): the three items left open by compliance-rest part 3.* Not built; fresh builders build
them on the existing fix queue, its agreement, step-up and audit.

* **Domain controller fixes.** A fix never edits the Default Domain Policy or the Default Domain Controllers Policy. It writes
  to an EasyRMM-owned GPO, "EasyRMM Compliance - Domain Controllers", created if missing and linked to the Domain Controllers
  OU, through ADR-0083's existing backup and Import-GPO path (never a direct SYSVOL write). It runs only on the controller
  chosen for the domain (`activedirectory.Service.Chosen`) and is refused on any other computer. It has a preview, step-up
  and an audit row.
* **BitLocker.** The fix queue hands off to the existing EnableBitLocker flow. The order is: escrow the recovery key to the
  server and confirm it is stored, then encrypt. It is refused when the computer has no TPM, or when escrow fails.
* **Guards.** The deny-logon, built-in Administrator disable and rename rules are in ADR-0073's amendment of this date. Each is
  a guard with a typed lift, like `ports_checked`, `lockout_exposed` and `domain_controller`.
* **Proof.** On the vCenter test domain only, through `run_on.py`, with names prefixed `EasyRMM-P1-`: link a test GPO only to OU
  `EasyRMM-Test`, test guards only with a throwaway local account on the domain Windows 11 VM, check WinRM after each step, never
  enable BitLocker for real on a VM (prove the no-TPM refusal and the escrow-first order in tests), and remove everything made.

*Built 2026-12-04 (decided in review; guards and BitLocker, where the build differs from the amendment above).*

* **Controls.** Six new Windows controls (`win.accounts.admin-disabled`, `win.accounts.deny-network|interactive|rdp|service|batch`) in the
  two Windows baseline profiles, tier 3, with the `deny_logon` and `last_admin` guards (ADR-0073 amendment).
* **BitLocker hand-off.** `win.bitlocker.protected` has a fix: tier 3, its own warning `warn.t3.bitlocker.v1`, no undo (turning
  BitLocker off stays on the computer's BitLocker tab). Its `apply_ref` is `{kind: "winmod", action: "bitlocker.enable"}`. Order: the
  queue refuses a computer whose inventory has no TPM (or reports none), before anything is recorded; then the agreement, typed name
  and step-up; then the module's escrow gate (`EnableReady`) before a job exists; the agent checks the TPM again, escrows the recovery
  key, waits for the server to verify it, and only then encrypts. A refusal by the gate puts the item back to open and is audited
  (`compliance.fix.dispatch_failed`). The volume is `C:`, used space only. A job that ends well marks the item applied and the re-scan
  says whether the volume is protected.

*Built 2026-12-04, part 2 (decided in review): domain controller fixes and renaming.*

* **Domain controller fixes.** The four registry-based controls (`win.dc.kerberos-types`, `kdc-default-types`, `ldap-signing`,
  `ldap-channel-binding`) have a tier 3 fix with its own warning (`warn.t3.dc.v1`). It runs the Group Policy module's new action
  `group_policy.dc_compliance_apply`, which writes the value with `Set-GPRegistryValue` into the GPO "EasyRMM Compliance - Domain
  Controllers" (created if missing, linked to the Domain Controllers OU) and refuses the Default policies. The queue refuses
  any computer but the controller chosen for the domain (`not_chosen`, before anything is recorded). The preview is the control's
  preconditions: the exact key, value and GPO. Step-up, the typed name and the audit row (`winmod.group_policy.dc_compliance_apply`
  with the setting) are the framework's. No undo from the queue: the module keeps a backup before each change, and the Group Policy
  tab restores it.
* **Security-template settings are not written (decided in review).** User rights, security options and account policies live in
  GptTmpl.inf. The GPO import path drops a file the backup does not list, and editing `Backup.xml` crashed the Group Policy Management
  Console on the test domain, so no safe write was found. On a domain controller these items are not offered; the console shows
  "Fix in Group Policy Management" with the exact path (for example "... Security Settings > Account Policies > Password Policy >
  Minimum password length"). A server refuses the fix too (`not_offered`).
* **Renaming.** `accounts-rename-admin` and `accounts-rename-guest` (secedit `NewAdministratorName` and `NewGuestName`, tier 2). The fix
  asks for the new name (1 to 20 letters, digits, spaces, dots, dashes, underscores; not the old name). It goes to the script as
  `rename-admin=NAME`, is kept on the item (migration 00192) so an approval renames to the agreed name, and is in the job's options
  and so in the audit row; the setting's result value is the new name.
