# ADR-0089: Windows Firewall Management Module

| Field      | Value                |
| ---------- | -------------------- |
| Status     | Accepted; implemented (checked 2026-12-03) |
| Date       | 2026-11-28           |
| Decided by | Decided in review    |

## Context

Windows Defender Firewall is the host firewall on every managed Windows device,
and it is where a technician looks first when a service is unreachable or when
a customer asks "is this machine locked down?". Today an operator must open a
remote session to read a profile, list rules or open a port. The hardening
module (ADR-0054) can turn the profiles on, but it neither shows nor edits
rules, and nothing tells an operator that a device has drifted from what the
organization expects.

Operators need to:

- See each profile (Domain, Private, Public): enabled, default actions, logging.
- List and filter rules, and read one in full.
- Create, edit and delete rules, and change a profile.
- Define what an organization expects (a policy template) and see which devices
  have drifted from it.

## Decision

Add a **Windows Firewall** non-role module (`windows_firewall`) to the Windows
module framework (ADR-0073), beside NTP, LAPS and WinRM. It is offered on every
Windows device with the agent and has no toggle.

The actions are named `windows_firewall.<action>`, as the framework requires an action to carry its module's name. Every device-side action is an embedded Windows PowerShell 5.1 script pinned by
SHA-256, run as the existing `winmod` job kind, using the `NetSecurity` module
(`Get-NetFirewallProfile`, `Get-NetFirewallRule`, the port, address and
application filters, `New-NetFirewallRule`, `Set-NetFirewallRule`,
`Remove-NetFirewallRule`, `Set-NetFirewallProfile`). No `netsh` text parsing, no
registry writes, no direct policy-store writes.

### Actions

| Action                  | Permission         | Kind                      |
| ----------------------- | ------------------ | ------------------------- |
| `windows_firewall.status`       | `device.view`      | snapshot read, hourly     |
| `windows_firewall.rules`        | `device.view`      | snapshot read (filters)   |
| `windows_firewall.rule_get`     | `device.view`      | read                      |
| `windows_firewall.rule_create`  | `device.configure` | change, confirmed         |
| `windows_firewall.rule_update`  | `device.configure` | change, confirmed         |
| `windows_firewall.rule_delete`  | `device.configure` | change, confirmed         |
| `windows_firewall.profile_set`  | `device.configure` | change, confirmed         |

**Permissions.** Reading is the module's gate (the device is a Windows device
the caller may see) and `device.view`. Writing needs `device.configure`, the
permission the other non-role modules use for changes; a typed confirmation
(`<action>:<subject>`) is required, as for WinRM. No new permission is added.
The two rights are checked by the framework before a job exists; the script
never decides who may call it.

**Status** (`windows_firewall.status`) returns the three profiles (enabled, default inbound and outbound
action, logging of allowed and blocked traffic, log file and size) and counts
of rules (total, enabled, inbound, outbound).

**Rules** lists rules with optional filters: `direction`, `action`, `enabled`,
`profile`, `program` (substring, case-insensitive), `search` (substring of the
display name) and `limit`. A row carries the rule's identity, direction,
action, enabled, profile, protocol, ports, program and remote addresses. A
structured result may not exceed 64 KiB (ADR-0073), so the script drops rows
from the end until the result fits and reports `total`, `returned` and
`truncated`. Rule lists are read from the three filter collections in bulk and
joined by instance ID, because a per-rule filter lookup takes minutes on a
computer with several hundred rules.

**Rule writes** are keyed by the rule's display name. The display name may not
hold `* ? [ ]`: the cmdlets treat those as wildcards and a delete must never
match more than the rule named. A write that finds no rule, or more than one,
changes nothing and fails with `not_found` or `ambiguous`. Parameters are
validated on the server (direction, action and profile are enums; protocol,
port lists, program and addresses have patterns; ports need TCP or UDP) and
again are read by the script from standard input only, never put into a
string. A rule that `create` adds carries the group `EasyRMM`, so that the
console can tell what it made.

**Profile set** changes `enabled`, `defaultInboundAction` and
`defaultOutboundAction` of one profile, and logging options. Turning a profile
off or setting its inbound default to Allow is allowed but audited by name.

### Templates and drift

A **firewall template** is an organization's statement of what a device's
firewall should be:

```json
{
  "profiles": { "Public": { "enabled": true, "defaultInboundAction": "Block" } },
  "rules": [
    { "ensure": "present", "displayName": "Allow RDP from LAN", "direction": "Inbound",
      "action": "Allow", "protocol": "TCP", "localPort": "3389", "remoteAddress": "LocalSubnet" },
    { "ensure": "absent", "displayName": "Legacy FTP" }
  ]
}
```

Templates are stored per organization (`firewall_templates`). Two presets ship
in the server and can be copied into an organization: `default-deny` (every
profile on, inbound Block, outbound Allow, no rules) and
`allow-known-services` (default-deny plus ICMP echo and RDP from the local
subnet). A template is validated when saved (names, enums, ports, at most 200
rules, at most 64 KiB).

**Drift detection** compares a device with a template and stores the last
result per device (`firewall_drift`). It uses the device's stored snapshots of
`windows_firewall.status` and of `windows_firewall.rules` with `{"enabled": true}`, so a check
starts no job and works from what the console already knows; when a snapshot is
missing the check answers that the device must be read first. Findings are:

- `missing`: a rule that must be present is not.
- `mismatch`: a rule is present but a stated attribute differs (listed).
- `forbidden`: a rule that must be absent is present.
- `profile`: a profile setting differs.

A result is `compliant`, `drifted`, or (when the rules read was truncated, so
absence cannot be proven) `drifted` with `incomplete` set. Drift is read, not
repaired: the operator fixes a finding with the rule actions above.

Reading templates and drift needs `device.view`; saving or deleting a template,
and running a drift check on a device, need `device.configure` (the check
writes a row and an audit entry). Row-level security scopes both tables by
organization and, for drift, by site, like every tenant table.

### API

- `GET/POST /api/v1/firewall/templates`, `PUT/DELETE /api/v1/firewall/templates/{id}`
- `GET /api/v1/firewall/presets`
- `GET/POST /api/v1/devices/{id}/firewall/drift`

Device actions use the existing `/devices/{id}/winmod/{action}` and
`/devices/{id}/winmod-read/{action}` routes.

### Console

A **Firewall** tab on every Windows device: a card per profile, a drift
indicator with a template picker, a searchable and filterable rules table, and
create, edit and delete dialogs.

## Consequences

- No new permission and no new role matrix change; operators who may configure
  a device may change its firewall, and every change is audited with the rule
  name.
- Drift is an advisory check against snapshots, at most as fresh as the last
  read (five minutes while the tab is open, hourly for the status).
- The module cannot edit rules that Group Policy owns (the policy store is not
  the local store); `Set-NetFirewallRule` against such a rule fails and the
  error is shown.
- Migration `00114` also adds `windows_firewall` and the missing `winrm` to the
  module name checks of the toggle, snapshot and alert tables.

## Amendment (2026-12-05): the agents stay reachable

A change in this module must never stop the EasyRMM agent, the EasyPatch agent or MeshAgent from reaching the server,
because the agent is the only way to undo it.

- **`profile_set` with `defaultOutboundAction` = Block** is allowed only together with allow rules that the product adds
  first: one for each agent program found on the computer (found from the services that run them), DNS (UDP and TCP port
  53) and DHCP, all in the group `EasyRMM-AgentGuard`. This keeps outbound lock-down possible. Refusing Block outright
  was the other choice; it was not taken because an operator may need it. The script refuses (`agent_not_found`) when it
  cannot find the EasyRMM agent's program, refuses (`would_cut_agent`) when an enabled outbound Block rule already names an
  agent program (Windows applies a Block rule before any allow rule), and after the change opens a connection to the
  server the agents are connected to now; if that fails, it puts the old setting back (`agent_unreachable`).
- **`rule_create`** is refused by the server (`would_cut_agent`, a 409) when it is an enabled outbound Block rule that
  matches the agents' connection: any program or an agent program, the port the server's address uses (443 or the
  configured port, MeshCentral's port), an address list that holds the server's address, or port 53 for every program.
  The server knows the addresses from its own configuration.
- **`rule_update`** makes the same check on the computer, on the rule as it would be after the change.
- **`rule_update` and `rule_delete`** refuse (`agent_guard_rule`) to change or remove a rule of the `EasyRMM-AgentGuard`
  group while a profile blocks outbound traffic.

## Amended 2026-12-05 (decided in review): rule identity, new fields and policy actions

[ADR-0101](0101-firewall-library-editing-and-inbound-policy.md): a rule is identified by its policy store and `Name`, and writes go to the persistent store by exact `Name`. Rules from Group Policy or the service stores are read-only. New fields, a rule library and the inbound policy actions are added. A change to a rule EasyRMM did not add runs behind a 3-minute revert kept by the agent's round trip. A `displayName`-only call keeps today's behaviour. Status: proposed, being built.
