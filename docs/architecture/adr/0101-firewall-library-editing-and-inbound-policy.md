# ADR-0101: Firewall rule library, editing every rule, and the inbound policy wizard

* Status: Accepted, built except the items under "Still to come" (Release A shipped in 1.0.0-rc.24 and Release B, the wizard on both
  platforms and the Windows revert of a rule EasyRMM did not add, in 1.0.0-rc.27; both 2026-12-06). Proposed on 2026-12-05 from the
  firewall, SSH and AD CS plan, revision 2. See "Release A: what ships and what is still to come" and "Release B".
* Asked for by the owner (2026-12-05), with his answer to Q1: the wizard keeps existing allow rules and offers a
  per-rule disable, and never deletes one. Everything else is decided in review and can be overturned by the owner.
* Builds on: ADR-0089, ADR-0090, ADR-0051, ADR-0054, ADR-0073, ADR-0076, ADR-0055 (step-up), ADR-0083, ADR-0099
  (Hyper-V's host runner pieces, generalised in `winmod/hostrun`).
* Amends: ADR-0089 (rules identified by policy store and Name; new fields; GPO and service-store rules read-only;
  policy actions; a change to a rule EasyRMM did not add runs behind a 3-minute revert kept by the agent's round trip);
  ADR-0090 (rule fields; replace; the wizard may block new inbound connections in EasyRMM's own table, which "Chains"
  ruled out, only behind keep-or-revert; add, replace and remove get a typed confirmation; prune's revert moves onto
  `linuxrevert`, armed before removing); ADR-0051 and ADR-0054 (apply and undo refuse while a change is armed);
  ADR-0099 (host runner pieces generalised in `winmod/hostrun`, behaviour unchanged).

This ADR also holds the **keep-or-revert contract** (the Safety sections) that ADR-0102 and ADR-0103 use.

## Decisions in short

* A rule library (about 25 entries) in `server/internal/fwcatalog`, offered in both Add forms and in the org template
  editors.
* Drop-downs for every field on both platforms; fields follow the backend.
* Any rule the form can express can be edited, whoever added it. A change to a rule EasyRMM did not add runs behind a
  3-minute revert.
* An inbound policy wizard on one computer, both platforms, all four Linux backends, behind keep-or-revert.
* Not done: fleet policy, outbound policy, turning on an inactive ufw or firewalld. Raw text edit and "Open in Group
  Policy" come in wave 2.

## Scope

| Item | When | Why |
|---|---|---|
| Rule library (≈25 entries); "Add from library" in both Add forms **and** in the org template editors (Windows drift templates, Linux templates) | **Release A** | Asked; one idea of "template", not three |
| Linux drop-downs: action (+ ufw `limit`), direction, family, protocol (+ ICMP echo), port, address with this computer's networks, interface, zone, firewalld service or ufw profile | **Release A** | Asked |
| Windows drop-downs: program (installed software → its executables → browse on the host), service, profiles, interface type and adapter, protocol, ICMP type, ports with keywords, addresses with keywords, action, direction, edge traversal | **Release A** | Asked |
| Edit Windows local-store rules by (store, `Name`); GPO and service-store rules read-only | **Release A** | Asked |
| Edit Windows rules EasyRMM did not add: inbound in Release A; outbound behind the 3-minute round-trip revert | **Release A** / **Release B** (FW1b) |  |
| Edit Linux rules the form can express, any table, chain or zone, all four backends; foreign ones behind the 3-minute revert | **Release A** | Asked |
| Policy wizard on one computer, both platforms, all four Linux backends | **Release B**, after the skeleton proof | Asked |
| Raw text edit (nftables, firewalld rich rules), tier 3, revert | **W2** | Needs the revert |
| "Open in Group Policy" from a GPO-sourced rule | **W2** | |
| Fleet policy; outbound policy | **not planned** | Not asked; outbound can cut the agent |

## Safety: one open change per computer, keep or revert

### The contract (both platforms, every module that uses it)

1. **`opId` first.** The console makes `opId` (UUID; Hyper-V's name and rules: a new one after any refusal) when the
   dialog opens. The server records the change (`device_changes`, §2.5) in the transaction that creates the job.
2. **Preview first** (wizard, sshd settings, host keys): apply refuses 409 `preview_required` unless a preview of the same
   specification (`specSha`) ran on the computer within 15 minutes.
3. **One open change per computer, across modules.** The **host** is authoritative: a change record plus a lock (Linux:
   `/var/lib/easyrmm-change/current` under `flock` on `/var/lib/easyrmm-change/.lock`; Windows:
   `HKLM:\SOFTWARE\EasyRMM\Change\` value `current` under `Global\EasyRMM-Change`). While one is `armed` or
   `reverting`, every write of the firewall modules (add, remove, replace, enable, disable, profile, template,
   prune), sshd settings, host keys, hardening apply and undo, and Hyper-V's external-switch actions refuses
   `revert_pending`. Read-only actions never persist anything while armed (`nft_migrate` is skipped). The **server**
   refuses the same early, from `device_changes` (§2.5).
4. **Window:** 10 minutes by default, 5–30; 3 minutes for a foreign-rule edit (§2.4). The deadline is computed on the
   host. Two clocks guard it: wall clock (deadline, UTC) and monotonic time (elapsed since arming, same boot). It
   reverts on **whichever comes first**, so a clock stepped back does not lengthen the window.
5. **Armed before anything changes.** The saved state and the revert runner are written and proven runnable first. On
   Windows the task is started once with `-Probe`, which must record `probedAt` within 30 s. On Linux the units are
   loaded and `systemctl list-timers` shows the timer. If arming fails, nothing changes (`revert_unavailable`).
6. **Allow rules first, block last.** There is never a moment when the block applies without the allows.
7. **Self-check:** read back; for sshd, connect to every SSH port on the host and read `SSH-2.0-`. Failure reverts at
   once (`probe_failed`).
8. **Keep and revert are serialised.** Both take the host lock and act only if the record is `armed`. Keep sets `kept`,
   then removes the runner, then persists, then releases the lock. The revert sets `reverting`, restores, **reads back**,
   then sets `reverted` or `revert_failed`. Keep returns the host's final state: `kept`, or `already_reverted`
  . The server shows the host's record.
9. **Who keeps:** the wizard, sshd and host-key changes need a person's **Keep** (their sign-in is what is at risk; the
   agent's reachability proves nothing). A foreign-rule edit is **kept automatically** when its keep job
   completes a fresh round trip to the agent (the agent is what is at risk).
10. **Keep is delivered fast:** Linux keep and revert-now are native and take the quick lane; on Windows `Quick` is
    allowed for short scripts (WP-M1). If a keep has not reached the agent, the banner says "Keep not delivered yet"
    and a late keep answers `already_reverted`.
11. **Undo after keep** puts back only what is still as the change left it (ADR-0051's rule) and names the rest.

### Linux: `internal/linuxrevert`

One POSIX `sh` library (`internal/linuxrevert/revert.sh`, `//go:embed`, shellcheck `-s sh`), used three ways:
`linuxfw.go` concatenates it into the firewall script; `agent/sshmgr` runs it with `/bin/sh` (the agent imports the
embedded text); hardening's `linux.sh` carries a **pinned copy** of its 12-line `rv_busy` (a Go test asserts the copy is
byte-identical), so hardening's Go stays untouched.

* **Functions:** `rv_lock`, `rv_busy`, `rv_arm <opId> <module> <seconds> <kind> <files…>`, `rv_keep <opId>`,
  `rv_status`, `rv_restore` (the body of `restore.sh`), `rv_clean` (records older than 7 days).
* **Folder:** `/var/lib/easyrmm-change/<opId>/` (0700 root): `meta` (module, kind, deadline UTC, window, boot ID,
  monotonic start), `state`, saved files (`files/<n>` + `files.list` with path, mode, owner, SHA-256, or "absent"),
  `runtime/` (saved runtime state per kind), `restore.sh` (fixed text from the library with only the ID substituted;
  its SHA-256 pinned in Go tests). Outside the agent's state, so uninstall leaves it.
* **Trigger:** `/etc/systemd/system/easyrmm-change-<opId8>.service` (`Type=oneshot`, `ExecStart=/bin/sh
  /var/lib/easyrmm-change/<opId>/restore.sh`, `After=network-pre.target nftables.service firewalld.service ufw.service
  ssh.service sshd.service ssh.socket`) and `.timer` with `OnCalendar=<UTC deadline>`, `OnActiveSec=<window>`,
  `Persistent=true`, `AccuracySec=1s`, enabled `--now`. Stamp files `/var/lib/systemd/timers/stamp-easyrmm-change-*`
  are removed at cleanup.
* **Restore order**: files first; then per kind, reloading **only a running** service:

| Kind | Runtime restore | Saved files put back |
|---|---|---|
| `fw-nft` | our table `inet easyrmm_fw` loaded from its saved text with `nft -f`, or deleted if it did not exist | `/etc/easyrmm/firewall.nft` |
| `fw-ipt` | delete every rule commented `easyrmm:policy:<opId8>` (`iptables`, `ip6tables`) | a persistence file (`/etc/iptables/rules.v4`, `rules.v6`, `/etc/sysconfig/iptables`, `ip6tables`) is restored **only if** it now holds the `<opId8>` tag (un-kept rules leaked to disk); otherwise left alone |
| `fw-ufw` | `ufw delete` each rule commented `easyrmm-policy-<opId8>`; `ufw default <saved> incoming` | — |
| `fw-firewalld` | `--remove-service/--remove-port/--remove-rich-rule/--remove-source` for each recorded addition, runtime and `--permanent` (no reload); a changed target goes back with `--permanent --set-target` and one reload | — |
| `fw-rule` (foreign edit) | the saved rule put back at its place, found by its neighbours' text (nft `replace … handle` for a replace; insert for a remove) | as `fw-nft`/`fw-ipt` |
| `sshd` | `daemon-reload`; restart `ssh.socket` when socket-activated and ports changed, else `reload` the service if active; `semanage port -d` if the change added one; `restorecon` on restored files when SELinux is enabled | drop-in, main file if an `Include` line was added, socket override, host key files |

  Then it reads the result back (rules or `sshd -T` ports and a banner on each port) and writes `reverted` or
  `revert_failed` with what failed. Finally it disables and removes its own units.
* **No systemd** (`/run/systemd/system` absent): `revert_unavailable`. Containers: `container`.

| Event in the window | Result |
|---|---|
| Agent stopped, killed, crashed, upgraded or uninstalled | The timer (PID 1) fires at the deadline |
| Restart, back before the deadline | Runtime-only changes are gone at boot; files changed at once are still there. The timer fires at the deadline (or `OnActiveSec` after boot, whichever comes first); the restore is idempotent |
| Off across the deadline | `Persistent=true` fires after boot, **after** the firewall and ssh units (`After=`) |
| Suspend across the deadline | Realtime timers fire on resume |
| Keep and the deadline at the same moment | One lock; the second finds `kept` or `reverted` and does nothing |

### Windows: Hyper-V's host pieces, generalised once (`winmod/hostrun`, package HR)

HR starts after X2 merges into `int/hyperv`. It moves code; Hyper-V's behaviour, paths, names and SDDL are unchanged.

| What | Change | File |
|---|---|---|
| Registry, mutex, folder, file, task helpers | moved out of hvlib into a shared library. Each takes a root name (`HyperV`, `Change`, `CA`). hvlib keeps one-line wrappers with today's names, so `Get-RunnerFolder` is `Get-HostRunFolder 'HyperV'` | new `server/internal/winmod/hostrun/src/lib.txt`; cut from `server/internal/winmod/hyperv/hvlib/src/lib.txt` l.460–560 and l.993–1127 (at `37ef562d`) |
| `Register-OpTask` | takes an array of triggers (Hyper-V passes `-AtStartup` as today) | same |
| `prefix()` python | moved out of `hyperv/gen.sh` into a shared file; every `gen.sh` calls it | new `server/internal/winmod/hostrun/prefix.py`; `server/internal/winmod/hyperv/gen.sh` |
| Hyper-V scripts | regenerated (new pins, same bytes in behaviour) | `server/internal/winmod/hyperv/*/scripts/`, `*/pins.go`, `hvlib/hvlib.go` (include list) |
| Change revert (WP-X's revert core, built once) | `Install-ChangeRevert`, `Lock-Change`, `Read-Change`, `Write-Change`, `Test-ChangeBusy`, `Invoke-ChangeKeep`, plus the start-up and due rules below | `hostrun/src/lib.txt`; `hostrun/hostrun.go` (Go constants, pins, tests) |
| Uninstall rule | keeps `EasyRMM\Change` while a change is `armed`/`reverting`, and `EasyRMM\CA` while a restore runs; removes them otherwise | `agent/cmd/easyrmm-agent/removal_hyperv_windows.go`, `removal_hyperv.go` (roots list) and test |
| Hardening busy check | Windows hardening refuses apply and undo while a change is armed (a pinned copy of `Test-ChangeBusy`, identity test) | `server/internal/jobs/hardening/windows.ps1` (one hunk) |

**The change revert:**
* **Record:** `HKLM:\SOFTWARE\EasyRMM\Change\Ops\<opId>`, value `entry`, uses the journal v1 envelope (contract §1.2
  fields that apply: `journalVersion`, `opId`, `kind`, `action`, `state`, `revision`, `bootTime`, `createdAt`,
  `updatedAt`, `endedAt`, `error`). It adds `revert {module, deadlineUtc, windowSeconds, tickAtArm, saved, probedAt,
  keptAt, result}`. `current` names the armed `opId`. All writes go under `Global\EasyRMM-Change`, with `Flush()`.
* **Runner file:** each module's `gen.sh` builds its own runner, `<module>-revert.ps1`, from hostrun's library plus the
  module's restore functions. It is pinned and written to `%ProgramFiles%\EasyRMM\Change\` (protected DACL) as
  `<module>-revert-<sha8>.ps1`.
* **Task:** `EasyRMM change revert <opId8>`, SYSTEM. Its action is `Get-RunnerCommand`'s inline check (exit 9 on owner,
  DACL or hash mismatch). It has three triggers:
  * at start-up;
  * once at arming + 1 min, repeating every minute for the window + 15 minutes;
  * once at the deadline + 1 minute with `StartWhenAvailable`.
* **Due rule:** the runner reverts when the UTC time is past the deadline, or when (same boot) `TickCount64` elapsed
  ≥ window. Otherwise it exits.
* **At start-up:** it waits up to 5 minutes for `MpsSvc` and `BFE` to run before restoring. It writes
  `reverted` only after reading the rules and profiles back.
* **Refused:** a machine `AllSigned` policy, Task Scheduler off, AppLocker or WDAC (caught by the dry run).

| Event in the window | Result |
|---|---|
| Agent service or its watchdog stopped, agent upgraded | The task fires on its next minute after the deadline |
| Restart before the deadline | The start-up run does nothing; the minute trigger resumes |
| Off or asleep across the deadline | Start-up trigger, or the `StartWhenAvailable` trigger, reverts on boot or wake |
| Task blocked by policy | Caught by the dry run; nothing changed |

**Who else uses HR:** FW3W and FW1b (firewall); C1 (CA restore, root `CA`, its own runner and steps, §5.4); Hyper-V
WP-X (switch revert, root `Change`; the integrator tells its builder). Hyper-V's `hvrun` is not used for these: it runs
VMMS-job sequences. The CA restore uses the same primitives with its own small runner.

### A change to a rule EasyRMM did not add

Remove, replace, disable, or edit of a rule whose owner is not EasyRMM runs behind a **3-minute** change. It covers Linux
`rule_remove`/`rule_replace` (FW2) and Windows `rule_update`/`rule_delete`/enable-disable (FW1b). The **server** sends
the keep job as soon as the change's result arrives. When the agent claims and runs it (a fresh poll after the change),
the change is kept. If the change cut the agent, no keep arrives and the host reverts at 3 minutes. Until FW1b lands,
Windows outbound rules EasyRMM did not add are **read-only** in the console; inbound ones are editable behind X1's guard
(they cannot cut the agent).

FW1, FW2 and FW1b extend X1's `would_cut_agent` to every new write path. It refuses:
* an outbound block that could match the server's address or port, or DNS;
* removing or disabling an outbound allow while that profile's or chain's outbound default is block;
* touching loopback, `established,related`, ICMPv6 ND/RA, Windows **Core Networking**, firewalld `ssh` and
  `dhcpv6-client`, or a rule that allows a session open now.

### Server: `server/internal/changes` (package CH) and the shared banner

* **Table `device_changes`:**
  * columns: `id` (= `opId`), `organization_id`, `site_id`, `device_id`, `module` (`firewall_policy`, `firewall_rule`,
    `linux_ssh`, `hyperv_switch` later), `kind` (`manual`, `roundtrip`), `status` (`previewed`, `armed`, `kept`,
    `reverting`, `reverted`, `revert_failed`, `refused`, `undone`, `unknown`), `spec` jsonb, `spec_sha`, `preview`
    jsonb, `previewed_at`, `apply_job_id`, `keep_job_id`, `window_seconds`, `host_deadline`, `host_state` jsonb,
    `created_by`, `created_at`, `kept_by`, `kept_at`, `closed_at`;
  * a partial unique index on `device_id` where status is `armed` or `reverting`;
  * RLS by organization and site.
* **Gate:** `changes.Gate(ctx, tx, device, module, action)`. It refuses `revert_pending` for gated actions. It is called
  from `jobs.CreateNativeJob` (`server/internal/jobs/native.go`, one hunk, CH), from `CreateHardeningJob`
  (`server/internal/jobs/hardening.go` l.285, one hunk, CH), and from winmod through a per-module gate list in
  `server/internal/jobs/winmod.go`. That list is a generalisation of X3's `OperationGate`, made in WP-M1 after X3
  merges.
* **API** (`httpapi/changesapi`):
  * `GET /api/v1/devices/{id}/changes` (open and last 20);
  * `POST …/changes/{opId}/keep` (tier 1, the change's permission);
  * `POST …/changes/{opId}/revert` (tier 2).

  The server maps the module to its keep and revert-now action. After the host's deadline it reads the module's status
  (at deadline + 2 min, then hourly) and settles the row from the host's record.
* **Holds:** keep and revert-now jobs are never held by Hyper-V's host holds. WP-M1 adds them to the exempt list in
  X3's `delivery.go` claim rule.
* **`web/src/components/RevertBanner.tsx`** (CH): countdown, "Test your sign-in from where you usually connect",
  **Keep the change**, **Revert now**, delivery state ("Keep not delivered yet"), and the outcomes. It is used by the
  firewall wizard, prune, foreign-rule edits, sshd and host keys, and (by Hyper-V WP-X) the switch revert.

---

## Firewall

### Fields and drop-downs

**Linux.** `linuxfw.Rule` gains `family`, `interface`, `service`, `icmpType`, protocols `icmp`/`icmpv6`, ufw action
`limit`.

| Field | Values | nftables | iptables | ufw | firewalld |
|---|---|---|---|---|---|
| Action | allow, deny, reject (+ limit) | yes | yes | yes, + limit | rich rule verdicts |
| Direction | in, out | yes | yes | yes | in only |
| Family | both, IPv4, IPv6 | yes | ip/ip6tables | yes | rich |
| Protocol | tcp, udp, any, ICMP, ICMPv6 | yes | yes | tcp/udp/any | yes |
| ICMP type | echo-request | yes | yes | no | rich `icmp-type` |
| Port | port or range | yes | yes | yes | yes |
| Address | typed; chips: this computer's networks (inventory), management networks | yes | yes | yes | source |
| Interface | the computer's interfaces (`ip -o link`) | `iifname`/`oifname` | `-i`/`-o` | `in on` | not a rule field (zone binding) |
| Zone | all zones, default marked | — | — | — | yes |
| Service | firewalld services; ufw profiles | — | — | profile | service |
| Comment | text | yes | yes | yes | — |

`rule_key` hashes the rule's **6** words today (`linuxfw.go` l.151–153); a rule with the new fields empty is hashed in
the old form, so drift keys stay stable (unit test pins old keys).

**Windows.** New parameters: `ruleId` = `{store, name}` (§3.4), `service`, `localAddress`, `interfaceType`,
`interfaceAlias`, `icmpType`, `edgeTraversalPolicy`; port keywords `RPC`, `RPCEPMap`, `IPHTTPSIn`, `IPHTTPSOut`,
`Teredo`, `PlayToDiscovery`.

| Field | Drop-down source |
|---|---|
| Program | `programs` read (Uninstall keys: name, publisher, `InstallLocation`, `DisplayIcon` executable) → `program_files` (executables under the folder, depth ≤ 3, ≤ 200) → **Browse on this computer…** (`browse` read: folders and `.exe`, local fixed volumes, no UNC, device or `..` paths); Any; System. Inventory names show at once. **Store (packaged) apps** are listed as "not supported here" |
| Service | `choices`: `Win32_Service` name, display name, path |
| Profiles | Domain, Private, Public, Any |
| Interface type, adapter | Any, Wired, Wireless, RemoteAccess; `Get-NetAdapter` names |
| Protocol, ICMP type | Any, TCP, UDP, ICMPv4, ICMPv6, GRE, IGMP, number; echo request/reply, unreachable, time exceeded |
| Ports, addresses | typed; keyword chips (LocalSubnet, DNS, DHCP, WINS, DefaultGateway, Internet, Intranet); management networks |
| Action, direction, edge traversal | Allow/Block; In/Out; Block, Allow, DeferToUser, DeferToApp |

### Editing rules that are already there

* **Windows identity**: a rule is (`PolicyStoreSourceType`, `Name`). Lists read
  `Get-NetFirewallRule -PolicyStore ActiveStore` with each rule's store source and GPO. Writes go through
  `Get-NetFirewallRule -PolicyStore PersistentStore -Name <name>` (exact; exactly one, else `not_found`), so a GPO copy
  of a predefined rule with the same `Name` is never touched. Rows sourced from `GroupPolicy`, `StaticServiceStore` or
  `ConfigurableServiceStore` are read-only (`managed_by_policy`). `ruleId` refuses `* ? [ ]`. A `displayName`-only API
  call keeps today's behaviour. **FW1 owns the only "by Name" change; Hyper-V W3 uses `ruleId`** (X5).
* **Linux:** `linuxfw/parse.go` turns each listed rule into the form's fields (`editable`, `fields`, `why`, `owner`:
  `easyrmm`, `policy`, `other`). `rule_replace`:
  * nftables: `nft replace rule … handle <h>` after re-reading the text at the handle (X1's check; `changed_meanwhile`);
  * iptables: `-R <chain> <n>`, `n` found again by exact text;
  * ufw: insert then delete the old by text (IPv6 twin as removal does);
  * firewalld: add then remove, runtime and permanent.
* **firewalld layers**: listings compare `--list-all` with `--permanent --list-all`. An edit of a rule present
  in only one layer refuses `runtime_differs`, showing both.
* **Guards** on every write: X1's `would_cut_agent` (extended, §2.4), `would_cut_ssh` on every SSH port, the change lock
  (§2.1.3), and for owner `other` the 3-minute round-trip revert.

### The rule library

`server/internal/fwcatalog`, one Go list, `GET /api/v1/firewall/library`. Entry: `id`, `label`, `description`,
`platforms`, `rules[]`, `scope` (any, local, management), `firewalld`, `ufw`, `warning`, and `resolve` for entries whose
port is the host's own (`ssh` → sshd's ports; `rdp` → `RDP-Tcp\PortNumber`).

| id | Label | Rules | Platforms | Default scope |
|---|---|---|---|---|
| ssh | SSH | **the host's sshd ports** (every `Port` from `sshd -T` with `/run/sshd` made, plus `ssh.socket` `ListenStream`); 22 when unknown | both | any |
| http, https, http-alt | Web | 80; 443; 8080, 8443 | both | any |
| rdp | Remote Desktop | **the host's RDP port** (`HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp\PortNumber`), tcp+udp | both (xrdp: 3389) | management |
| winrm-http, winrm-https | WinRM | 5985; 5986 | Windows | management |
| dns, dhcp-server, ntp | DNS, DHCP, time server | 53 tcp+udp; udp 67; udp 123 | both | local |
| smb | File sharing | 445 | both | local, warns on any |
| ping | Ping | ICMPv4 8, ICMPv6 128 | both | any |
| ldap, ldaps, kerberos, global-catalog, rpc, dc | Directory services and a DC composite | 389; 636; 88, 464; 3268–3269; RPCEPMap + RPC | Windows | local |
| ca-enroll | Certificate enrollment (DCOM) | RPCEPMap + RPC | Windows | local |
| smtp, submission, imaps, pop3s | Mail | 25; 587; 993; 995 | both | any |
| mssql, mysql, postgresql, syslog | Databases, syslog | 1433; 3306; 5432; 514 | as fits | local |

### The wizard

**Questions, in the owner's order:**
1. *Default is block:* new inbound connections are blocked. Windows: which profiles (all three by default). Linux: the
   backend.
2. *Allow return traffic:* on and locked, with the reason.
3. *Allow services:* the library for the platform. Entries are **pre-ticked** where the host listens now (from the
   preview's `listening`). SSH (Linux) and RDP (Windows, when enabled) are always present on their real ports. Each has
   a scope: anywhere, local networks, management networks, typed addresses. Extra ports can be added.
4. *Fully allowed networks:* typed addresses and ranges. Chips offer:
   * **addresses of people signed in now** (SSH, RDP and WinRM peers the host sees);
   * the computer's own networks;
   * "your address as EasyRMM sees it", marked "public address: may differ from what this computer sees behind NAT or
     VPN";
   * "the EasyRMM server" (unticked; "EasyRMM never connects in").
5. *Virtual networks on this computer*: the preview finds bridges (`virbr*`, `lxdbr*`, `docker0`, `br-*`,
   `podman*`, `cni*`) whose DHCP or DNS listeners run on the host. It adds "accept DHCP and DNS from local virtual
   networks", shown and **on by default**; turning it off needs a typed acknowledgement of the listed bridges.
6. *Ping:* anywhere, management only, or block.
7. *Existing allow rules* (owner Q1): kept. The review lists them with a per-rule **Disable** (Windows: rule set to
   disabled, recorded, re-enabled by revert and undo; never deleted). These are shown but never offered:
   * Core Networking;
   * firewalld `ssh` and `dhcpv6-client`;
   * rules covering open sessions;
   * role ports on role servers (AD DS, DNS, DHCP, CA, file, print, Hyper-V).

   On Linux, rules in ufw, firewalld and iptables stay effective as they are (no disable: those tools have none, and
   deleting is never done). **On bare nftables** our drop is final across tables. So the allows FW2's
   parser can read are **imported** into EasyRMM's table, tagged `easyrmm:policy:keep:<opId8>` and pre-ticked; unticking
   one is the "disable". Rules it cannot parse are listed, and apply refuses until each is acknowledged.
8. *Window:* 10 minutes (5–30).

**Spec:**
```json
{ "opId": "uuid", "revertMinutes": 10, "profiles": ["Domain","Private","Public"],
  "icmpEcho": "any|management|block",
  "services": [{ "id": "ssh", "from": "any|local|management|custom", "addresses": [] }],
  "extraPorts": [{ "protocol": "tcp", "port": "8443", "from": "any" }],
  "management": ["10.20.0.0/24"], "virtualNetworks": true,
  "keep": [{ "ref": "<rule id>", "disable": false }], "acknowledged": ["<rule id>"] }
```

**Preview result:** `backend`, `before`, `after`, `changes[]`, `listening[] {protocol, port, address, process}`,
`willBlock[]`, `sessions[] {protocol, port, from, covered}`, `bridges[]`, `existingAllows[] {id, text, offered, why}`,
`unparsed[]`, `reloadDrops[]` (firewalld), `warnings[]`, `refusals[]`, `serverAddresses[]`.

**Per platform** (Linux follows hardening's shape: **new TCP and UDP** are dropped; GRE, ESP, IGMP and MLD pass and the
preview says so):

| | nftables (also when ufw/firewalld are installed but off) | iptables legacy | ufw active | firewalld running | Windows |
|---|---|---|---|---|---|
| Fixed accepts first | `ct state established,related`, `iif lo`, ICMP/ICMPv6 errors, ND/RA/MLD, DHCPv4 replies (`udp sport 67 dport 68`), DHCPv6 client | same, tagged | built in | built in | stateful; Core Networking untouched |
| Allows | services, management, virtual networks, imported keeps, in our table | inserted ACCEPTs tagged | `ufw allow … comment easyrmm-policy-<opId8>` | `--add-service/--add-port`, rich rules for scopes, `trusted` for management, runtime and permanent | rules `EasyRMM-P-<opId8>-NN`, group "EasyRMM policy", **`-Profile Any`** |
| Block | `ct state new meta l4proto { tcp, udp } drop` last in our `input` chain (built as a SYN-only TCP drop plus `ct state new` UDP: see "Corrections at the wizard integration") | the same two rules appended last in INPUT (v4, v6) | `ufw default deny incoming` | none when the zone's target is `default`/REJECT/DROP; `--set-target=DROP` only when ACCEPT, listing `reloadDrops` | `DefaultInboundAction Block`, `Enabled True` on chosen profiles |
| Persisted | at keep | at keep, v4 **and** v6 | at once (reverted by tagged deletes) | at once (reverted by removals) | at once (reverted by the runner) |

**Windows extras:** the preview reads `AllowInboundRules` per profile, both local and effective. If Group Policy sets it
False → `inbound_rules_blocked_by_policy`. If only the local value is False, it is set True inside the change and
reverted with it. `AllowLocalFirewallRules` False by GPO → `local_rules_ignored`. A GPO-set inbound default →
`managed_by_policy`. `DefaultOutboundAction` is never touched (asserted before and after).

**Refused before any change:**
* `managed_elsewhere` (hardening's list), `container`, `no_firewall_tool`;
* `revert_unavailable`, `revert_pending`, `preview_required`;
* `would_cut_session`: an open SSH, RDP or WinRM session not covered;
* `no_way_in`: no SSH (Linux) or RDP/WinRM (Windows) allowance from anywhere and no management network;
* `unacknowledged_rules`; `runtime_differs` (firewalld target change only); the three Windows policy refusals.

Docker-published ports are not filtered by an inbound policy, and the preview says so.

### Actions and tiers

Tier 2 = typed `<action>:<subject>`; tier 3 = typed computer name + step-up.

| Action | Platform | Tier | Permission | New or changed |
|---|---|---|---|---|
| `windows_firewall.status`, `.rules`, `.rule_get` | W | 0 | `device.view` | ActiveStore, store source, fields, `offset` paging |
| `.choices`, `.programs` (snapshots 1 h), `.program_files`, `.browse` | W | 0 | `device.view` | new |
| `.rule_create`, `.rule_update`, `.rule_delete`, `.rule_enable` | W | 2 | `device.configure` | `ruleId`, fields; owner `other` → 3-minute change (FW1b) |
| `.policy_preview`, `.policy_status` | W | 0 | `device.view` | new |
| `.policy_apply`, `.policy_undo` | W | 3 | `device.harden` | new |
| `.change_keep` (Quick), `.change_revert` | W | 1 / 2 | the change's permission | new (one pair for policy and foreign edits) |
| `linux_firewall` `status`, `rules` | L | 0 | `script.run` | zones, services, interfaces, parsed fields, change record |
| `rule_add`, `rule_remove`, `rule_replace` | L | 2 | `device.harden` | typed confirm; fields; owner `other` → 3-minute change |
| `policy_preview` | L | 0 | `script.run` | new |
| `policy_apply`, `policy_undo` | L | 3 | `device.harden` | new |
| `change_keep`, `change_revert` | L | 1 / 2 | the change's permission | new; native, quick lane |

### Data shapes

* `device_changes` (§2.5) holds every change; the current kept policy is the latest `kept` `firewall_policy` row.
* Host records for undo: Linux `/var/lib/easyrmm-fw/policy.json`; Windows `HKLM:\SOFTWARE\EasyRMM\Change\Policy`
  (`firewall`): what the kept policy added, disabled and set.
* Linux snapshots gain `zones`, `services`, `interfaces` (migration on `linux_firewall_snapshots`); rule entries gain
  `editable`, `fields`, `why`, `owner`. Windows rows gain the new fields, `store`, `gpo`.
* API (FW3S):
  * `GET /api/v1/devices/{id}/firewall/policy`;
  * `POST …/policy/preview` {spec};
  * `POST …/policy/apply` {opId, specSha, confirm} (step-up);
  * `POST …/policy/undo` {confirm} (step-up).

  Keep and revert go through `changes` (§2.5). Linux edit: `PUT /api/v1/devices/{id}/firewall/linux/rules/{ruleId}`.
  `GET /api/v1/firewall/library`; `GET /api/v1/me/address` (`httpapi.ClientIP`, `middleware.go` l.32).

### Console

* Rules tables: one `RowMenu` from right-click and "…": Edit, Duplicate, Enable/Disable, Delete. Read-only rows say why
  ("Set by Group Policy", "The form cannot show this rule") and offer Copy.
* Shared forms in `web/src/components/firewall/`: `WindowsRuleForm` (device tab **and** the GPO editor), `LinuxRuleForm`,
  `LibraryPicker` (also in both template editors), `ProgramPicker`, `AddressChips`. The host file browser moves to
  `web/src/components/hostbrowse/` (Hyper-V's import changes in the same commit).
* Wizard dialog: Policy → Services → Networks → Existing rules → Review (diff; `willBlock` in red; refusals) → Apply
  (typed name, step-up). Then `RevertBanner`.

### What is refused and why

§3.4 and §3.6, plus: outbound or forward policy; turning on ufw or firewalld (ADR-0051: breaks Docker); local edits of
GPO or service-store rules; raw iptables and ufw text; any change on a computer without systemd (Linux) or where the dry
run fails (Windows).

---

## Release A: what ships and what is still to come

**Shipped in 1.0.0-rc.24:**

* The keep-or-revert contract: `internal/linuxrevert` (Linux), `server/internal/changes` (one open change per computer,
  keep, revert, the settle watcher) and the banner in the console. Hardening apply and undo refuse while a change is open.
* The rule library (`fwcatalog`) and "Add from the library" in both Add forms.
* Windows rules: edited by their own `Name`, new fields, the program, service and adapter drop-downs, `rule_enable`,
  Group Policy and service-store rules shown read-only with the reason.
* Linux rules: the new fields, `rule_replace` on all four backends, zones, services and interfaces read from the computer,
  a change to a rule EasyRMM did not add behind the 3-minute revert, prune moved onto `linuxrevert`.
* The console forms, one right-click menu on both tabs, and a typed computer name with a step-up on every Linux replace and removal
  of a rule.
* The keystore changes that the later releases need (credential kinds, sealing while the keystore is sealed).

**Still to come:** the inbound policy wizard on both platforms (FW3S, FW3L, FW3W, FW4b), the Windows revert of a rule
EasyRMM did not add on the outbound side (FW1b), "Add from the library" in the organization template editors, the
management-network chips, the raw text edit and "Open in Group Policy" (wave 2). Until the wizard ships, outbound
rules EasyRMM did not add stay read-only on Windows.

## Release B: what ships in 1.0.0-rc.27

**Shipped:** the inbound policy wizard on Windows (Windows Firewall) and Linux (nftables, iptables, firewalld, ufw): preview, apply,
keep or revert, take away; the server side (`fwpolicy`, `fwpolicyapi`, the ports route `GET /devices/{id}/firewall/policy/ports`);
the console wizard; the revert of a Windows rule EasyRMM did not add (`foreign_update`, `foreign_delete`, `foreign_enable`); and the
shared Windows keep, revert and status jobs (`windows_change`, script `change_control`).

**Still to come** (wave 2): "Add from the library" in the organization template editors, the management-network chips for the
computer's own networks and the EasyRMM server, the raw text edit and "Open in Group Policy". SSH (ADR-0102) and AD CS (ADR-0103) are
not in this release.

## Corrections at the wizard integration (decided in review, 2026-12-06)

* **One keep and revert path on Windows.** A policy and an undo are kept, put back and read by `change_control` through the
  `windows_change` jobs, the same as a rule change (`firewall.ChangeModuleFor(name, perm)`). The wizard has no keep, revert or
  status script of its own. `change_control` reports the record's `kind` and `saved`, and the server stores them with the change when
  it is kept, since the computer drops its record soon after; a kept undo marks the policy it took away as undone.
* **`policy_undo` is sent what the policy saved.** The computer's journal of a kept change does not last, so the undo job carries the
  saved policy from the server's record (`hostState.saved`). Without it the computer alone answers `no_policy`.
* **hostrun's persist hook is gone.** `Invoke-ChangeKeep` took a script block to run once the change was kept; nothing passed one, and
  the AST check bans calling a value as a command, so `gen.sh` had to cut the line from the firewall scripts. The hook never had a
  part in the way back (the way back is the scheduled task and the record, which exist before any change is made), so it was removed
  instead of being allowed.
* **Settled records are cleaned.** Windows keeps a record under `HKLM\SOFTWARE\EasyRMM\Change\Ops\<id>` for every change. The server
  names the changes it has closed as kept, reverted, undone or refused at least ten minutes ago (`changes.SettledIDs`), the job that
  arms the next change carries the list (`_clean` on the foreign actions, `clean` on the wizard's apply and undo), and the computer
  drops the records that are kept or reverted (never an open one, a failed revert or the current one). Linux does the same with
  `p-clean=`. Records older than seven days go either way.
* **The way back lands within a minute after the deadline.** The watch looks every 5 seconds, and the restore waits for the firewall
  services; reverts were seen 20 to 25 seconds after the deadline. The console says "within a minute".
* **The Linux block lets a TCP packet that starts no connection through.** The plan's rule drops every new connection
  (`ct state new meta l4proto { tcp, udp } drop`). On a computer that did not track connections before, a session that was open before
  the change has no tracking entry; its next packet is seen as new and dropped, so the plan's rule can cut the operator's own session
  (observed in two fresh namespaces: the plan's rule cut it, the SYN-only rule did not). The wizard drops TCP packets that carry SYN
  without ACK, and `ct state new` UDP. A TCP packet without SYN opens no connection, so this is no hole. A UDP exchange that started
  just before the change may have to repeat, and the preview says so. Test: `TestPolicyScriptKeepsAConnectionOpenBeforeTheChange`.
* **The undo is in the console.** While a kept policy is in place the wizard offers **Take the policy away** (the computer's name typed,
  a second factor, then the same keep or revert).
* **Migrations 00201 and 00202.** 00201 holds the `linux_ssh` module name and the three native job kinds (`linux_ssh`,
  `windows_firewall`, `windows_change`) in one list; 00202 is the files of a script run. The Linux wizard's `ssh_ports` column was
  already in 00199.
* **Native jobs with no arguments** carry an empty argument list; the column is not null.

## Corrections from the builders (decided in review, 2026-12-06)

* **Windows `ruleId`** is the rule's `Name` as plain text, not `{store, name}`. Writes always mean the local store;
  `rule_get` takes an optional `store` to read a Group Policy copy. `displayName` stays on every write, as the subject of
  the typed confirmation. Fields at their default are left out of a rule's JSON.
* **Windows refusals:** `managed_by_policy`, `core_networking`, `foreign_outbound` (until FW1b) and `session_open` (a
  turn-off or deletion of an inbound TCP allow rule while someone is connected through its ports; `allowSessionCut`
  overrides). A block of `IPHTTPSOut` counts as a block of port 443 for the agent guard. The console shows each reason.
* **Linux:** ufw and firewalld rules carry no EasyRMM tag, so every removal or replacement of one is a change to a rule
  EasyRMM did not add (3 minutes, kept by the round trip). A refusal on the computer settles the change as `refused`,
  and the run succeeds with the reason, since a failed run would roll the settlement back. A replace of a rule the list
  shows as not editable is refused (`not_editable`). `limit` counts as an allow for the guards.
* **The ports of SSH and Remote Desktop are never guessed.** The library's SSH and Remote Desktop entries follow the
  ports the computer reports (the Linux `rules` read carries `sshPorts` from `ss`, `sshd -T` and a socket-activated
  sshd; the Windows `choices` read carries `rdpPorts` from the registry and `sshPorts` from OpenSSH Server's
  configuration) and are off in the console until it has reported them. The safety checks on the computer still assume 22
  when sshd says nothing, since there the careful choice is the usual port.
* **Typed confirm on a Linux removal:** `DELETE .../rules/{ruleId}` needs a step-up and the computer's name (`confirm`),
  like the replace.
* **Prune** is a registered change (`linux_firewall_prune`). The console keeps it in the one banner;
  the old card and `POST .../template/keep` (and the `keep` mode) are gone.
* **Blockers:** `changes.AddBlocker` stays, with its test. Hyper-V's operation records register it when WP-M1 joins the
  two (`hyperv_switch` writes, the gate list in `jobs/winmod.go`).
* **Migrations 00197 to 00199:** credential kinds and key sizes, `device_changes`, and the Linux firewall's drop-down
  columns (`zones`, `services`, `interfaces`, `ssh_ports`). Each goes down to rc.22's schema and up again (a test).

## Stage 0 corrections (decided in review, 2026-12-06)

Where the stage 0 code and this ADR differed, the code won:

- **Composite `dc`** is LDAP, LDAPS, Kerberos, Global Catalog, RPC, DNS and SMB.
- **ICMP** rules are carried as `icmp` or `icmpv6` with `icmpType: echo-request` (IPv4 type 8, IPv6 type 128). The Linux check is structural until FW2 adds the type to the rule.
- **Windows port keywords** `RPC` and `RPCEPMap` live in the library as ports. FW1 extends `PortsPattern` to accept them.
- **`Expand` for `ssh` and `rdp`** falls back to ports 22 and 3389 only when none are given. The wizards must always pass the host's real ports.
- **Keep or revert (device changes):** the window is 60 to 1800 seconds in the service and 20 to 3600 in the shell library; the 5 to 30 minute rule is the caller's. The default is 600 seconds (180 for a round trip). The statuses `unknown` and `revert_failed` close a change, so a computer is not held shut for ever. The server's own keep leaves `kept_by` empty and is audited as `automatic`.
- **Shell library:** every public function ends with `RV_RESULT <code> [detail]`. The library finds `restore.sh` through `RV_LIB`, so scripts run through `linuxrevert.Script`. The nftables restore replays only the `easyrmm_fw` table.
