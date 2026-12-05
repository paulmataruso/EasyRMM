# ADR-0090: Linux firewall management

* Status: Accepted (2026-11-28). Implemented: detection, listing, rule add
  and remove, per-organization templates, drift check and apply, and the
  device's **Firewall** tab.
* Builds on: [ADR-0017](0017-scripts-and-jobs.md) (scripts and jobs),
  [ADR-0028](0028-software-deployment.md) and
  [ADR-0051](0051-hardening-linux-computers.md) (a fixed script compiled
  into the server, its input as arguments, its result read from the last
  line of output).

## Context
MSPs open and close ports on the Linux servers they manage all day, and
each distribution has its own tool: Debian and Ubuntu servers run ufw or
bare nftables, Rocky and Fedora run firewalld, older machines run
iptables, and Docker and Kubernetes add their own rules to whichever is
there. Doing it by SSH is slow, leaves no record, and cannot say whether a
fleet still matches what the organization decided.

The hardening module (ADR-0051) already looks at the firewall, but only to
decide whether a baseline is in place. It does not list rules, add or
remove one, or compare a computer with an organization's standard.

Three facts shape the design:

* **ufw and firewalld sit on top of nftables or iptables.** Their rules are
  also rules of the layer below, but changing the lower layer behind them
  corrupts what they believe they hold. The tool a person uses is the one
  to manage.
* **An unattended rule can lock people out.** A `deny` for the SSH port
  cuts off the only way to repair the computer. The agent connects
  outward, so it survives; the administrator does not.
* **Results are asynchronous.** A job reaches the computer at its next poll
  (ADR-0017). The console cannot read a firewall live; it shows what the
  last job found and starts a job to read again.

## Decision

### The job
A firewall action is a job of the kind `linux_firewall`. It goes through
the job pipeline unchanged: signed, delivered at the next poll, run once
as root, reported, cancellable, audited as `device.linux_firewall`. The
agent needs no new code: it runs a signed script with arguments, as it
does for hardening.

The jobs package gains one seam for kinds another package owns (native
jobs: `jobs.CreateNativeJob`, `jobs.RegisterNative`). The `jobs` table has a
`native` JSON column the owning package fills (`{action, templateId, mode}`
here), and the owning package reads the result of each successful run in
the result's transaction, as ADR-0051 does for hardening. A result it
cannot use fails the run with the reason. The seam is generic so that the
next module does not touch `jobs` again.

The script is `server/internal/linuxfw/linuxfw.sh`, Bash 4.4 or later
(Debian 12, Ubuntu 22.04, Rocky 8, Fedora). One script serves all actions;
the first argument chooses one:

| Action | Does | Needs |
|---|---|---|
| `status` | detects the backend and reports it | `script.run` |
| `rules` | detects it and lists rules, chains or zones, and ufw profiles | `script.run` |
| `rule_add` | adds one rule | `device.harden` |
| `rule_remove` | removes one rule by the id `rules` reported | `device.harden` |
| `template_apply` | `mode=check` reports which of a template's rules are present; `mode=apply` adds the missing ones, then checks | check: `script.run`; apply: `device.harden` |

Arguments are `key=value` words, never script text. The server validates
every value (action, direction, protocol, port or range, address or
prefix as parsed by `net/netip`, zone, a comment of letters, digits and
`. _ : / -`) and the script validates them again, then quotes them. Nothing
is passed to `eval` or a shell line; commands run with argument arrays.

The last line of output is `EASYRMM-LINUXFW-RESULT-V1 ` and one JSON
object: `action`, `ok`, `error`, `message`, `backend`, `layer`, `active`,
`version`, `available`, `persistent`, `note`, and, when the action listed
rules, `rules`, `chains`, `appProfiles`, and for `template_apply`
`template: {mode, items, extras}`. A refusal the console should show
(no firewall, firewall inactive, rule would cut SSH) is `ok: false` with
`error`, exit status 0; the run succeeded in doing what was asked, which
was to say no. Unknown fields, unknown backends and oversized lists make
the server refuse the result.

### Detecting the backend
In order, the first that is running is the backend; the others found are
listed as `available`:

1. **firewalld**: `firewall-cmd --state` says running.
2. **ufw**: `ufw status` says active.
3. **nftables**: `nft list tables` lists a table. This includes
   iptables-nft rules, which are nftables tables; they show through
   nftables and `layer` says `iptables-nft` or `nftables`.
4. **iptables (legacy)**: `iptables --version` says legacy and `iptables -S`
   holds rules, or nothing else was found.

A firewall installed but not running is reported as such, and EasyRMM does
not start it. A computer with none reports `backend: none`.

### Reading rules
Rules are read from the backend's own commands: `nft -a list ruleset` (with
handles), `iptables -S` and `ip6tables -S` (the filter table), `ufw status
numbered` with `ufw app list`, and `firewall-cmd` per active zone (ports,
services, rich rules). Each rule keeps its raw text and an **id** the
script can find it by again:

* nftables: `family table chain handle`. Handles are stable.
* iptables: `v4|v6 CHAIN rule-text`. Removal finds the rule's current line
  number by exact text, never by a number read earlier.
* ufw: the rule's text. Removal finds the number in a fresh listing.
* firewalld: `zone|port|8080/tcp`, `zone|service|http` or `zone|rich|text`.

A removal whose rule has gone says so and reloads the list; it never
removes another rule in its place.

### Adding rules
A rule is `{action: allow|deny|reject, direction: in|out, protocol:
tcp|udp|any, port, address, zone, comment}`. `address` is the remote end:
the source of an inbound rule, the destination of an outbound one. A
`tcp` or `udp` rule needs a port; an `any` rule needs an address, since
otherwise it would allow or block everything.

Each backend gets its native form:

* **ufw**: `ufw allow in from ADDR to any port P proto tcp comment C`.
* **firewalld**: `--add-port` for a plain inbound allow, a rich rule for
  anything else, to the runtime and the permanent configuration. firewalld
  rules here are inbound only.
* **nftables**: EasyRMM owns one table, `inet easyrmm` (`inet easyrmm_fw` since the 2026-12-04 amendment below), with `input` and
  `output` chains (priority -10, policy accept). Its rules go there,
  inserted at the top, each tagged `easyrmm:<key>` in its comment, where
  the key is a hash of the rule's fields. The table is saved to
  `/etc/easyrmm/firewall.nft` and loaded at boot by
  `easyrmm-firewall.service`. EasyRMM never edits the administrator's
  `nftables.conf` or other tables. A consequence, shown in the console's
  help: an `accept` in this table does not override a `drop` in another
  table's chain; `deny` and `reject` do work everywhere.
* **iptables**: inserted at the top of `INPUT` or `OUTPUT` with the same
  `easyrmm:<key>` comment, for IPv4 and IPv6 as the address allows. The
  rules are saved only where the computer already has a mechanism
  (`/etc/iptables/rules.v4` or `/etc/sysconfig/iptables`); otherwise the
  result says `persistent: false` and the console warns that a restart
  loses the change.

Adding is idempotent: a rule already present (`iptables -C`, the tag in
nftables, `ufw show added`, `firewall-cmd --query-*`) is not added twice.

**Lock-out guard.** A `deny` or `reject` for inbound TCP from anywhere to a
range that holds the SSH port (`sshd -T`, else 22) is refused by the
script. With an address it is allowed.

### Chains
Chains and their default policies (nftables base chains, iptables chains,
ufw's defaults, firewalld zone targets) are **read** and shown with the
rules. EasyRMM creates only its own table and chains and does not change
a system chain's policy or delete a chain: flipping a default to drop on a
remote machine is a decision for hardening (ADR-0051), which does it with
a record and an undo.

### Templates
A **template** is an organization's rule list for one backend (at most 64
rules), kept in `linux_firewall_templates`. Rules in templates are the
neutral form above, so one template serves every computer using that
backend. A device follows one template at a time
(`linux_firewall_snapshots.template_id`); assigning needs `device.harden`,
the organization's own template, and, once the device's backend is known,
the same backend. Creating a template needs `device.harden` in the
organization, and the row's policy allows writes only at organization
level.

### Drift
A **drift check** is `template_apply` in `check` mode. For each template
rule the script asks the backend whether it is present, with the same
test the add uses, and answers per rule index. For nftables and iptables
it also reports **extras**: rules EasyRMM tagged earlier that the template
no longer holds. The server stores the answer in `linux_firewall_drift`:
`in_sync` when nothing is missing and there are no extras, else `drifted`
with the count missing. Rules an administrator added by hand are not
extras; only EasyRMM's own are, since nothing else can be told apart on
every backend.

Drift is a comparison of what is **present**, not of the whole firewall: a
computer with more rules than its template is in step. **Apply** is the
same action in `apply` mode: it adds the missing rules (each through the
lock-out guard), never removes any, then checks again.

### Storage
Migration `00115_linux_firewall.sql`:

* `jobs.native`, the kind `linux_firewall`, and the column grant (the
  server's role reads every `jobs` column but the arguments, ADR-0063).
* `linux_firewall_templates` (organization-scoped; read within the
  organization, written at organization level).
* `linux_firewall_snapshots` (per device: backend, version, persistence,
  rules, chains, ufw profiles, the assigned template).
* `linux_firewall_drift` (per device: status, missing, per-rule items,
  extras).

Snapshots and drift are visible through their device's own policy and
written only with the system scope, by the result reader or by the
assignment after its permission check. A result of a run that started
earlier than the one already kept changes nothing.

### API and permissions
Reads answer with what the last job found; anything that reaches the
computer starts a job and answers `202` with it.

| Route | |
|---|---|
| `GET /api/v1/devices/{id}/firewall/linux/status` | backend and template state |
| `GET /api/v1/devices/{id}/firewall/linux/rules` | rules, chains, ufw profiles |
| `POST /api/v1/devices/{id}/firewall/linux/refresh` | read again (`status` or `rules`) |
| `POST /api/v1/devices/{id}/firewall/linux/rules` | add a rule |
| `DELETE /api/v1/devices/{id}/firewall/linux/rules/{ruleId}` | remove a rule |
| `PUT /api/v1/devices/{id}/firewall/linux/template` | assign or clear a template |
| `POST /api/v1/devices/{id}/firewall/linux/template/apply` | apply the template |
| `POST /api/v1/devices/{id}/firewall/linux/drift-check` | compare with the template |
| `GET /api/v1/firewall/linux/templates` | an organization's templates |
| `POST /api/v1/firewall/linux/templates` | create a template |

No new permission: viewing needs `device.view`; reading again and a drift
check need `script.run` on the device (as a hardening check does);
everything that changes a firewall or a template needs `device.harden`
(site administrators and above), as applying hardening does. Every job
is audited with the device, the action and the rule.

### Console
A **Firewall** tab on Linux devices with an agent: the backend and its
version, the rules with remove, **Add rule** (the form drops the direction
for firewalld and asks for a zone there), the default policies, ufw's
application profiles, and the assigned template with each rule marked
present or missing. The job's progress shows in the device's jobs; the page
reads again when the last firewall job ends.

## Consequences
* One script covers four backends and is tested with stand-ins for each
  tool (ufw, nft, firewall-cmd) on every `go test`, and with PostgreSQL for
  the stored state. It is **not yet run against real firewalls** on the
  supported distributions; changing paths (adding and removing) in
  particular need a run on the Proxmox test VMs before the module is
  called verified.
* iptables on a computer without persistence loses changes at restart; the
  console says so.
* nftables rules live in EasyRMM's table and so cannot override another
  table's drop. Editing an administrator's existing chains is deliberately
  not offered.
* Template drift ignores hand-added rules and does not remove anything.
  Removing rules a template no longer holds (the `extras`) is a console
  action for a later slice.
* Chains cannot be created or deleted from the console, nor policies
  changed.
* The generic native-job seam is now available for other Linux modules.

## Not decided here
* Windows Firewall (a Windows module, separate ADR).
* Drift alerts and scheduled drift checks (the alerting engine).
* Fleet-wide apply across many devices in one request.

## Amended 2026-12-04 (decided in review): removing the template's extras is a console action, with a lock-out guard

The last bullet of *Consequences* left this for a later slice. It is built, in three steps and with guards, because removing a rule can cut a server off.

* **Preview first.** `template_apply` has a mode `preview` (`POST /api/v1/devices/{id}/firewall/linux/template/preview`, `script.run`): it lists each rule EasyRMM added that the template no longer holds (nftables and iptables; ufw and firewalld tag nothing), as the firewall prints it, and says which must stay and why. It changes nothing (also checked with a real nftables in a Debian container: the ruleset is identical before and after). The server keeps the list with the time it was made (migration `linux_firewall_drift.extra_rules`, `previewed_at`).
* **Never removed**, whatever is asked: loopback rules, rules for established and related connections, any rule that allows the SSH port (read from `sshd -T`, default 22), a rule that names the address of an SSH session open now (`ss`), and anything the template itself holds. They are listed with the reason ("Stays: ...") and the console cannot pick them. Rules nobody tagged are never touched.
* **Removal** (`mode=prune`, `POST .../template/prune`, `device.harden`, **step-up**, audited with the keys and the revert time): the request carries the computer's name typed (`confirm`) and the keys to remove. The server refuses it (409 `preview_required`) unless a preview of the last hour exists, and refuses (422 `keys`) a key that the preview does not list as removable; the script refuses a key that is not an extra now or that is guarded. A removal uses the preview up: another needs a new one.
* **Automatic revert.** No hardening code does this, so it is the script's: before removing, it saves EasyRMM's nftables table and the iptables and ip6tables rules, removes the rules without saving anything permanent, and arms a revert that puts the saved rules back after **90 seconds**: a transient systemd timer unit (`easyrmm-fw-revert-<token>`, one-second accuracy) where systemd runs, so it survives the agent being stopped or restarted, and otherwise a process in a session of its own (`setsid`) unless `mode=keep` has cleared the marker. It refuses to remove anything when it cannot save the rules or has no `setsid` and `sleep` to wait with. The removal job's result gives the deadline; the console shows it with **Keep the change**, which sends `mode=keep` (`POST .../template/keep`): the agent reaching the server and the operator seeing the result is what proves the computer is still reachable. Keeping stops the unit (or clears the marker the fallback checks) and makes the rules permanent (nftables file, iptables persistence). If nobody keeps it, the rules return.
* **The console.** **Preview extra rules** (only when a drift check found extras) opens the list, then a typed computer name, then the removal.
* **Proven** with stand-ins for nft and ss (a table with two removable rules, loopback, established, SSH, an SSH-session address and a hand-added rule: only the two go, a preview changes nothing, nothing is removed without a way to revert, the saved rules come back after the time and not when kept), on PostgreSQL (preview required, name, keys that must stay, step through to keep), and by the console's tests. **Not run on a real firewall** except the preview in a container, and the revert has not been run against a real iptables-restore. `ufw` and `firewalld` have no extras.

## Amendment 2026-12-04 (decided in review): the module's own table, and ufw's IPv6 twins

A proof on Ubuntu 24.04 found two defects in rc.15.

* **Its own nftables table.** The module and the hardening firewall step
  (ADR-0051) both used `inet easyrmm`, so hardening's apply replaced the
  table and its undo deleted it, taking this module's rules with it. The
  module now owns `inet easyrmm_fw` and loads it at boot with
  `easyrmm-fw-rules.service` (file `/etc/easyrmm/firewall.nft`, as before).
  Hardening keeps `inet easyrmm` and `easyrmm-firewall.service`. The two
  tables do not share rules, so, as above, an `accept` here does not open a
  port that hardening's table drops; hardening opens the ports its apply
  found listening.
* **Computers that ran rc.15.** Before any action but `status`, the script
  looks for rules of this module (comment `easyrmm:<key>`) in `inet easyrmm`.
  It adds them to `inet easyrmm_fw` in the same order with the same
  comments (so their keys still match), then deletes them by handle from the
  old table. Hardening's rules there are not touched; the old table goes
  only when nothing is left in it and hardening has no rules file. If the
  load fails, the old rules stay where they are and the next action tries
  again. The persisted file is rewritten for the new table, and the old unit
  is removed only when it loaded this module's file.
* **ufw's IPv6 twin.** ufw adds a rule for IPv4 and one for IPv6 when both
  apply. The rule list shows the pair as one rule (the IPv4 line's text is
  its id), and removing it deletes both lines, highest number first. A
  rule that exists for IPv6 only is listed and removed by its own text.

## Amendment (2026-12-05): the agents stay reachable, and removals are checked

* **Server and script both refuse a rule that blocks the agents.** The server tells the script where the agents connect
  (`srv=host:port`: the console's address and MeshCentral's, from its configuration). A deny or reject is refused
  (`would_cut_agent`) when it matches outbound TCP to that port (and the address, when the rule has one), outbound traffic
  of any protocol to that address, outbound port 53 to anywhere or to a name server, or inbound traffic from that address
  or to the local ports replies arrive on. The server refuses first (409, no job); the script checks again with what only
  the computer knows (the addresses the agents are connected to now, its name servers). Template rules are checked when the
  template is made and again before `apply` changes anything. Blocking UDP 443 is allowed.
* **`rule_remove` re-reads before it removes.** An nftables rule id is `family table chain handle fingerprint`, where the
  fingerprint is the first 12 hex digits of the SHA-256 of the rule's text. The script reads the rule at that handle and
  refuses (`rule_changed`) when the text differs, the handle is gone, or the id has no fingerprint (an old list). Handles
  start again when a table is made again, so a handle alone can name another rule.
* **`rule_remove` refuses a rule the connection depends on** (`needed_rule`) when its chain also drops (policy drop, or a
  drop or reject rule): the established/related accept, loopback, SSH (every SSH port), a current SSH session's address,
  and the accepts for the server's port, the server's address and port 53. ufw (default deny for that direction) and
  firewalld (the SSH service or port in a zone that rejects the rest) are checked too. iptables is checked by the same
  rules. There is no override: such a rule is changed by changing the policy, not by removing it.
* **SSH ports are read, not assumed.** The guard uses every port sshd listens on (`ss -ltnp`), is set to (`sshd -T`, with
  `/run/sshd` made, which sshd needs and a socket-activated Ubuntu may not have yet) and `ssh.socket` listens on. 22 is used
  only when nothing says otherwise.
* A refusal the script makes carries a `code` in its result; the server fails the run with the reason and the console shows
  it above the firewall.

## Amended 2026-12-05 (decided in review): rule fields, replace, and the inbound policy

[ADR-0101](0101-firewall-library-editing-and-inbound-policy.md): rules gain family, interface, service and ICMP fields and a `rule_replace` action; the wizard may block new inbound connections in EasyRMM's own table (which "Chains" ruled out), only behind keep-or-revert; add, replace and remove need a typed confirmation; prune's revert moves onto `linuxrevert` and is armed before anything is removed. Status: proposed, being built.
