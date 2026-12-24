# ADR-0123: Importing clients and computers from TacticalRMM

* Status: Accepted (2026-12-23); server and console built.
* Refines: [ADR-0024](0024-enrollment-approval.md) (installing agents),
  [ADR-0071](0071-our-meshagent-alongside-others.md) (EasyRMM's MeshAgent beside other MeshAgents),
  [ADR-0096](0096-both-agents-on-every-device.md) (both agents on every device),
  [ADR-0122](0122-monthly-device-counts.md) (monthly device counts).
* Research: TacticalRMM 1.6.1 read from its source (server 271759af, agent 2.12.0, web 0.101.65, docs c8499f1),
  and the read calls of section 1 made once against a production TRMM 1.6.1 (section 9). Nothing was written to it.

## Context
An MSP that runs TacticalRMM (TRMM) and wants to move to EasyRMM has to make every client and site again by hand,
then install EasyRMM's agent on every computer, one site at a time, and check off which computers made it. The
computers already have TRMM's agent, and TRMM can run a script on them as SYSTEM or root. A TRMM installation is
production for the people who move: it must not lose an agent, and a key given to EasyRMM must not reach clients
that were not chosen.

What TRMM 1.6.1 offers and where it is weak:

* **API keys** (`X-API-KEY`) belong to a user and have that user's role. They skip two-factor sign-in.
* **A role can be limited** to Allowed Clients and Allowed Sites. Lists of clients, sites and agents are cut to them,
  and each per-agent call is checked. Three traps:
  1. **Both lists empty means every client.** A role whose only allowed site is deleted or unticked silently sees
     the whole installation.
  2. **Allowed Clients overrides Allowed Sites.** A site-level limit needs Allowed Clients left empty.
  3. **Run Script runs any code.** `POST /scripts/<agent_id>/test/` runs a body sent with the call, needing only
     Run Script. A key with it can do anything on the computers it can see, including removing TRMM's agent. It
     still cannot delete an agent's record: that is its own permission, Uninstall Agents.
* **Some calls are not limited** by the role: policies, scripts, custom field definitions and alert templates are
  global, and `POST /api/v3/newagent/` accepts any key and makes an agent record in any site.
* **Some reads act.** `GET /agents/bulkrecovery/` starts a recovery, and `GET /agents/<id>/ping/` reaches the
  computer. "GET only" is not a safe rule. A fixed list of paths is.
* **The API has no stability promise.** TRMM's documentation says it is made for TRMM's own web interface.
* **What can move.** EasyRMM's agent runs on Windows 10 and Server 2016 and later (amd64, arm64), and on Linux
  with systemd. TRMM also runs on Windows 7 to 8.1, Server 2008 R2 to 2012 R2, 32-bit Windows and macOS. Those
  stay on TRMM.
* **Both agents side by side** do not clash: their services, folders and MeshAgents have different names
  (ADR-0071). Two things interact:
  * TRMM's **Recover Mesh** kills every process whose name contains `meshagent`, EasyRMM's included.
  * TRMM turns Windows **automatic updates off** at install (`AUOptions=1`), and patches on its own schedule.

The owner's answers (2026-12-23): EasyRMM starts the install through TRMM; import computers only (no custom fields,
notes or scripts); EasyPatch patches a computer from its move on; ask for the API key each time and never keep it.
His standing rule for his own TRMM: "limit testing to certain sites, and never delete agents."

## Decision

### 1. What EasyRMM does to TRMM
* **It reads, and it runs EasyRMM's installer. Nothing else.** It calls only these paths, on the address the person
  gave, over HTTPS, following no redirect:

  | Call | Why | TRMM permission |
  |---|---|---|
  | `GET /core/dashinfo/` | the key works, and TRMM's version | any key |
  | `GET /clients/` | the clients and sites the key can see | List Clients |
  | `GET /clients/sites/` | the same, as sites | List Sites |
  | `GET /agents/?site=<id>&detail=true` | the computers of a chosen site | List Agents |
  | `GET /agents/<agent_id>/` | one computer, just before its install | List Agents |
  | `POST /scripts/<agent_id>/test/` | EasyRMM's installer on one computer (section 5) | Run Script |

  A path outside this list is refused in the client code, before a request is made, and a test fails if a new
  path is added without this table. EasyRMM never sends `DELETE`, `PUT` or `PATCH`, never calls `/api/v3/`, never
  uses TRMM's bulk actions, and never changes a TRMM setting, policy, agent or script.
* **TRMM's agent is never removed.** Removing it later is the person's own act in TRMM. The progress page says
  which moved computers still have it, and does not offer to remove it.
* **The key is never stored.** The browser holds it while the import page is open and sends it with each request.
  The server uses it for that request, or, for a running install (section 5), keeps it in memory for that run only,
  at most two hours, and forgets it when the run ends, is stopped, or the server restarts. It is never written to
  the database, a log, an audit record, an error message or a support bundle. A run whose key is gone stops and
  asks for it again.
* **The address** is typed by a platform administrator. EasyRMM refuses an address that is not HTTPS, and one that
  resolves to a loopback, link-local or cloud metadata address. A certificate the server does not trust is refused,
  unless the person pins it by its SHA-256 fingerprint, shown for them to compare.

### 2. Who may import
* **Super administrators only, with step-up sign-in** at Connect and again at Move computers. An import makes
  organizations and runs code on customers' computers, across tenants. Every step is audited (section 8).

### 3. The wizard
Settings → **Import from TacticalRMM**: Connect, Choose, Preview, Import, Move computers, Progress. No host or
command-line step.

1. **Connect.** The address and the key. EasyRMM reads `GET /core/dashinfo/` and refuses a TRMM older than 1.0
   with the version it found. It was designed against 1.6.1, and the parser accepts extra and missing fields.
2. **Choose.** Every client and site the key can see, with its number of computers. The page says plainly: *"This
   key can see N clients and M sites. If that is more than you allowed, stop and fix the role in TRMM: a role with
   no allowed clients or sites sees everything."* The person ticks sites. EasyRMM keeps the ticked sites as the
   import's allow-list and filters every later answer by it, whatever the key could see.
3. **Preview.** For each ticked site: where it goes in EasyRMM, its time zone (for a new site the IANA name most of
   its computers report in `timezone`, or chosen; an existing site keeps its own), and its computers.

   **The person can put any TRMM site into any organization and site** (the owner, 2026-12-24: *"I should be able
   to import any TacticalRMM client into any site/org in EasyRMM."*). Each TRMM site has its own destination:
   * **an existing site**, of any organization;
   * **a new site** in an organization the person chooses: an existing one, or a new one named after the client;
   * with nothing chosen, a site of the same name in the client's default organization (shown as *joins*, never
     merged silently), else a new one there.

   Several TRMM sites, also of different clients, may go to one site. The TRMM client has only a **default
   organization** for its new sites: the person's choice of an existing one, else the one of the same name, else a
   new one. A default organization that no site uses is not made, and the client is not linked to it. An earlier
   import's link comes before every choice, and an import does not change a link: a choice that contradicts one is
   refused, as are unknown IDs and IDs of clients and sites that are not of the import. A new site of a name its
   organization already has joins that site. Each computer is sorted into:
   * **Can move:** Windows 10 or Server 2016 and later, amd64 or arm64; Linux.
   * **Already in EasyRMM:** a device in the destination site with the same serial and host name.
   * **Stays on TRMM, with the reason:** macOS, an older Windows, 32-bit Windows.
   * **Offline in TRMM:** TRMM's own status says offline or overdue. These can be tried later.
   * **Needs a look:** a duplicate or junk serial, a host name that is in two TRMM sites, a name with `|` in it.
     The computers that an earlier import expects in the destination site from other TRMM sites count too.
   Nothing is written yet. The preview is the real import run in a transaction that is rolled back, as the CSV
   import does (ADR-0066), so it shows exactly what Import will do.
4. **Import.** Makes the organizations and sites, and the list of expected computers (section 4).
5. **Move computers.** Section 5.
6. **Progress.** Section 6.

### 4. What is imported
* **Clients become organizations, sites become sites**, unless the person chooses existing ones (section 3). Name
  and time zone only. TRMM has no address or notes for
  them.
* **Computers become expected computers, not devices.** A list per site: the TRMM agent ID, host name, serial,
  workstation or server (`monitoring_type`), operating system and architecture, last seen. An expected computer
  makes no alert, is in no device list or report, and counts in no month (ADR-0122). It becomes a device only when
  EasyRMM's own agent enrolls.
* **Not imported** (the owner's choice, and for reasons of its own): custom fields and their values, notes and
  descriptions, scripts and snippets, policies, checks, tasks, alert templates, patch policies, maintenance mode,
  users, roles, API keys, the key store, URL actions, history, inventory and software. Nothing of them is read.
* **A link table** keeps what came from where: the TRMM address, the kind (client, site, agent), TRMM's ID and
  EasyRMM's ID. A second run matches by ID, so a client renamed in TRMM is not made twice, and a name changed in
  EasyRMM is kept. Nothing is deleted from EasyRMM when it disappears from TRMM; the next preview lists it as
  *gone from TRMM*.

### 5. Moving computers
* **The person chooses the computers**, from the *Can move* ones of the imported sites, and confirms with step-up
  and a sentence naming the count and the sites: *"Install EasyRMM's agent on 12 computers in Main Office through
  TacticalRMM. Their TRMM agent stays."* The key must have Run Script for this step. EasyRMM tells the person to
  use a second key with Run Script and an expiry of a day, for this step only, and to keep the preview's key
  read-only.
* **One deployment token per site and run**, made for the run: it enrolls into that site only, expires after 24
  hours, may be used at most as many times as computers were chosen there, and is revoked when the run ends. It
  sits in the installer body sent to TRMM, so TRMM's audit log keeps a copy; that is why it is short-lived and
  limited.
* **One computer at a time per call, four at once.** Before each call EasyRMM reads `GET /agents/<agent_id>/` and
  goes on only if the computer is still in one of the import's sites, online, and a platform that can move.
  Then `POST /scripts/<agent_id>/test/` with EasyRMM's installer (`install.ps1` or `install.sh` fetched from this
  server, the same as an ordinary install) as SYSTEM or root, with a timeout of 600 seconds. The body is EasyRMM's
  own, fixed per release and platform; the run's audit record has its SHA-256.
* **The installer is safe to run again.** A computer that already has EasyRMM's agent answers *Already enrolled
  ... as device \<ID\>*, and that device is linked; nothing else changes on it.
* **EasyRMM's usual install follows:** the Defender exclusions (ADR-0070) and, when automatic installs are on,
  the EasyPatch agent (ADR-0096).
* **No retries by themselves.** A computer that TRMM could not reach, or whose run timed out, is shown as such, and
  the person can try it again. A run that ended without an answer is not repeated without the person.

### 6. Progress and matching
* **A computer has moved** when a device enrolled with the run's token in that site, and its serial and host name
  are the expected computer's; or when the installer's answer named the device. Otherwise:
  * a device of that site with the same host name only, or a shared serial, is offered for the person to confirm;
  * nothing is guessed across sites.
* **On a match** the device's role is set from `monitoring_type` unless someone set it in EasyRMM, and the link is
  kept.
* **The page shows, per site:** moved, waiting, not reachable in TRMM, cannot move (with the reason), and
  *still patched by TRMM*: the computer's `effective_patch_policy` (the policy in force, inherited or its own)
  approves updates. It also offers a copy of the waiting host names.
* **Patching after the move is EasyPatch's.** The progress page asks the person to turn off TRMM's patch policy for
  the moved computers, and shows each moved computer's TRMM patch policy as `GET /agents/<agent_id>/` reports it
  (`effective_patch_policy`).
  EasyPatch installs updates through Windows Update's own interface, which TRMM's `AUOptions=1` (Windows does not
  update by itself) does not stop; that is to be shown on the first moved computer. The setting stays on the
  computer, also after TRMM's agent is removed, until an EasyPatch Windows Update policy manages automatic updates
  (EasyPatch leaves the setting alone by default). The progress page says so. EasyRMM does not change TRMM's policy
  itself.

### 7. Records in EasyRMM
* `trmm_imports`: one per run of the wizard: the address (no key), who, when, the allow-list of TRMM sites, and the
  TRMM version.
* `trmm_links`: address, kind, TRMM ID, EasyRMM ID, first and last imported.
* `trmm_expected_computers`: per EasyRMM site, as in section 4, with its state (waiting, moved, cannot move,
  unreachable) and the device once matched.
* `trmm_moves`: each install call: computer, time, outcome (TRMM's answer cut to 4 KB), the token's ID (never the
  token).
* All are owned by an organization or a site, with the usual row-level security. When a device moves to another
  organization (ADR-0069), its expected computer and link stay with the old one, as a record of the import.

### 8. Audit
`trmm.connect` (address, version, counts seen), `trmm.preview`, `trmm.import` (counts made and joined), `trmm.move`
(per run: sites, number of computers, the installer's SHA-256, the token IDs), `trmm.move.computer` (per computer:
outcome), `trmm.link` (a person's confirmation of a match). Never the key.

### 9. Proving it on the owner's TRMM
The owner's TRMM is production. The proof keeps to the one test site he named, to his workstation in it, and to his
words. The names, counts and answers are kept in a private folder, never in the repository or a ticket.
* **The key is not limited by TRMM.** The owner gave a key of his own rather than a role cut to the site, so it sees
  every client and can do what his user can. That is a case the design must hold for anyway: the limit is EasyRMM's
  own allow-list (section 3) and the fixed list of calls (section 1), not TRMM's role. A role cut to the chosen
  sites stays the advice in the wizard.
* **Read (done 2026-12-23)** with a client that allows only the GET paths of section 1, follows no redirect, and
  keeps only the test site's answers; other clients are counted, never kept. It confirmed, on 1.6.1:
  * `GET /clients/` nests each client's sites, and `GET /agents/?site=<id>&detail=true` returns that site's
    computers only;
  * the list has `serial_number`, `plat`, `goarch`, `operating_system`, `monitoring_type` and `status` (online,
    offline, overdue), and the test site holds both computers that can move and a Mac that stays;
  * a computer's detail is about 300 KB (services and WMI) and has `timezone` and `effective_patch_policy`; on the
    workstation that already runs EasyRMM, TRMM's policy approves updates daily while EasyPatch patches it too.
* **Import** into the test organization of the proofs, dry run first.
* **Move one computer, the owner's workstation, only when he says so at that step.** It already has EasyRMM's agent,
  so the installer answers *Already enrolled* and the link is made; this proves the path without installing
  anything new. A fresh install needs a test computer in that site with TRMM and without EasyRMM; until there is
  one, that part is unproven.
* **After:** TRMM still lists the computer, online, with its agent. Its TRMM history shows the one script run.
* **Not tried on his TRMM:** Recover Mesh beside EasyRMM's MeshAgent (lab computer only), bulk behaviour, any
  other site.

### As built (2026-12-23)
* **Packages.** `server/internal/trmmimport` (the client is `client.go`, its fixed list `calls.go`) and
  `server/internal/httpapi/trmmimportapi`. Migration `00232_trmm_import.sql` makes the four tables of section 7.
  `trmm_imports` holds no organization or site (an import spans them), so only the platform reads it; the other three
  are owned by an organization or a site with the usual row-level security, and only the platform writes them.
* **Routes**, under `/api/v1/trmm-imports`, all a super administrator's. The key comes in the `X-TRMM-Key` header of
  the routes marked *key*, never in a body or URL:

  | Route | |
  |---|---|
  | `POST /connect` | step-up, key: `{address, certificateSha256?}` → 201 `{import, visible}` |
  | `GET /` | the imports |
  | `GET /{id}` | progress (matches first) |
  | `GET /{id}/visible` | key: the clients and sites the key sees |
  | `PUT /{id}/sites` | key: `{siteIds}`, the allow-list |
  | `POST /{id}/preview` | key: the choices → the plan, rolled back |
  | `POST /{id}/import` | key: the choices → the plan, written |
  | `POST /{id}/moves/confirmation` | `{computerIds}` → the sentence to confirm |
  | `POST /{id}/moves` | step-up, key: `{computerIds, address?, confirm}` → 202 the run |
  | `GET /{id}/moves/{runId}` | the run and each call |
  | `POST /{id}/moves/{runId}/stop` | stops the run |
  | `POST /{id}/computers/{computerId}/link` | `{deviceId}`: a person confirms a match |
  | `POST /{id}/patch-policies` | key: reads the moved computers' `effective_patch_policy` again |
* **The choices** (2026-12-24) are four optional maps by TRMM's ID in the body of preview and import:
  `timezones` (site ID to IANA name), `organizations` (client ID to the organization UUID that is its default),
  `sites` (site ID to an existing site's UUID) and `newSiteOrganizations` (site ID to the organization UUID its new
  site is made in, or `"new"` for one named after the client). A site is in `sites` or `newSiteOrganizations`, not
  both. A refusal names the map as its field. In the plan each site has `organizationId`, `organizationName` and
  `organizationNew`, `chosen` marks a join the person chose, and a client's `used` says whether a site is in its
  default organization. The `trmm.import` record has the choices as IDs (`chosenOrganizations`, `chosenSites`,
  `chosenNewSiteOrganizations`). No migration: the choices are not stored, the links are.
* **A run without its server.** Each call is a `trmm_moves` row; the run's server touches the rows it holds every 30
  seconds. A row left queued or calling for two minutes by a server that stopped is ended (not started, or no answer)
  and the run's tokens are revoked by any server's sweep, every minute.
* **Added to section 8:** `trmm.move.stop` (a person's stop) and `trmm.match` (an automatic match, with the role it
  set); `organization.create` and `site.create` for what an import makes; `enrollment_token.create` with purpose
  `trmm_import`.
* **Console** (`web/src/pages/settings/trmm`). Settings, **Import from TacticalRMM**, for super administrators: the
  list of imports and the six steps of section 3. The API key is held in the page's memory only (never storage, the
  URL, a query key or a body), is dropped when the wizard is closed or the page left, and is asked for again when
  a step needs it; Move computers always asks for its own. A running run is read every 3 seconds until it ends.
* **Tests** use a stand-in for TRMM 1.6.1 on a local listener, with answers written from 1.6.1's serializers and
  invented data; nothing was run against a real TRMM for this build.

### Picked computers (2026-12-24)
A TRMM site in an import is a **whole site** or **picked**, never both.

* **Whole site**, as above: all its computers, now and on later imports, go to the site's one destination.
* **Picked**: only the computers ticked under it are imported, and each is given its own destination: an existing
  EasyRMM site, in any organization. The TRMM site itself is not mapped: no organization or site is made, joined or
  linked for it or its client, and no time zone is read. Only each computer's expected-computer row and `agent` link
  are written. An import is refused while a picked computer has no destination; the preview shows it without one.
* A later import keeps a computer's destination unless another is chosen. A computer that has moved stays in its
  site; choosing another is refused.
* *Gone from TRMM* is said only of picked computers. The site's other computers, also those an earlier whole-site
  import listed, are left as they are, are no longer part of the import (progress, move, patch policies), and still
  count as expected at their site.
* The picked agent IDs are kept with the site in the import's allow-list. One picked before stays accepted when TRMM
  no longer lists it, so that an import can say it is gone.

## Rejected
* **The person runs EasyRMM's script inside TRMM by hand** (a Bulk Script on the site). The key would stay
  read-only, but the owner chose EasyRMM starting it, and the per-computer outcome is then only in TRMM's history.
* **TRMM's bulk actions:** no per-computer answer, offline computers silently miss it, and its permission also
  allows any command.
* **A script kept in TRMM and run by ID** (`/agents/<id>/runscript/`): it needs the person to paste and keep it in
  TRMM, and the same Run Script permission. Sending EasyRMM's body each time keeps the installer EasyRMM's own.
* **Creating devices from TRMM's agents:** a device that has never run EasyRMM's agent would alert as offline, count
  in a month, and have no key to trust.
* **Importing custom fields, notes and scripts:** not wanted now (the owner's answer). Scripts would also need an
  instance-wide read, since TRMM does not limit them by site.
* **Converting policies, checks and tasks:** the models differ (TRMM's disk check is percent free, per disk and N
  failures; EasyRMM's is percent used, fullest disk, over minutes). A wrong automatic conversion is worse than none.
* **Keeping the key, sealed, for re-runs:** not wanted (the owner's answer). A key that is never stored cannot leak
  from EasyRMM.
* **The beta API (`/beta/v1/`):** off by default in TRMM, and it covers only agents, clients and sites.

## Consequences
* EasyRMM depends on an API TRMM does not promise to keep. The paths are few; a refusal names the call and TRMM's
  version, and the client is tested against recorded answers of 1.6.1.
* A key with Run Script can run anything on the computers its role sees, whatever EasyRMM does with it. The design
  keeps EasyRMM's own use to the installer and to the chosen computers, and asks for that key only for the move,
  short-lived.
* TRMM's audit log keeps each run's installer body, with a deployment token that is by then expired or revoked.
* Macs, older and 32-bit Windows stay on TRMM.
* During the overlap, TRMM's Recover Mesh stops EasyRMM's MeshAgent; EasyRMM's own recovery (ADR-0069) is expected
  to bring it back, which is to be proven on a lab computer before it is relied on.
* A later step, not in this design: a single import token, with the agent reporting TRMM's agent ID at enrollment,
  so that a computer is matched by that ID instead of by serial and host name.
