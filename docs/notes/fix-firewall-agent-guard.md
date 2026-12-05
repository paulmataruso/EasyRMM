# fix/firewall-agent-guard: the firewall modules can no longer cut an agent off

A critic found that rc.20's firewall modules could already cut a computer off from EasyRMM (finding B1 and the SSH-port
finding). This branch fixes the four defects. Changelog text and proof are below. ADR-0089 and ADR-0090 each have an
amendment dated 2026-12-05.

## What changed (for the changelog)

* **Windows: a profile can block outbound traffic only with the agents allowed first.** `windows_firewall.profile_set` with
  the default outbound action Block now first adds allow rules (group `EasyRMM-AgentGuard`) for the EasyRMM agent, the
  EasyPatch agent and MeshAgent (found from the services that run them), DNS and DHCP. It refuses when it cannot find the
  EasyRMM agent (`agent_not_found`) or when an enabled outbound Block rule already names an agent program
  (`would_cut_agent`). After the change it opens a connection to the server the agents are connected to; if that fails it
  puts the old setting back (`agent_unreachable`). The guard rules cannot be changed or deleted while a profile blocks
  outbound traffic (`agent_guard_rule`).
  *Why allow-first and not "refuse Block":* an operator may need to lock outbound down, and a Block default with the agents
  allowed is as safe, because the agent keeps its connection and can undo the change.
* **Windows: outbound Block rules are checked.** `rule_create` is refused by the server (409 `would_cut_agent`) when an
  enabled outbound Block rule would match the agents' connection (any program or an agent program, the server's port, an
  address list holding the server's address, or port 53 for all programs). `rule_update` makes the same check on the
  computer, on the rule as it would be after the change.
* **Linux: `rule_add` refuses a rule that blocks the agents.** The server sends the script where the agents connect (the
  console's address and port, MeshCentral's). A deny or reject is refused (`would_cut_agent`) when it matches outbound TCP
  to that port (and address), any traffic to that address, outbound port 53, or inbound traffic from that address or to the
  ports replies arrive on. The server refuses first (409, no job); the script checks again with what only the computer knows
  (the addresses the agents are connected to, its name servers). Templates are checked when made and before apply.
* **Linux: `rule_remove` is checked.** nftables rule ids now carry a fingerprint; the script re-reads the rule by handle and
  refuses (`rule_changed`) when it is not the rule the operator saw (handles start again when a table is made again). It
  refuses (`needed_rule`) to remove what the connection depends on in a chain that also drops: established/related,
  loopback, SSH, the accept for the server's port or address, DNS. ufw, firewalld and iptables have the same guard.
* **Linux: the SSH guard reads the real ports.** Every port sshd listens on (`ss`), is set to (`sshd -T`, with `/run/sshd`
  made) and `ssh.socket` listens on is protected, not a fixed 22. Prune's keep-list now also keeps the accepts the agents
  need.
* **Console:** a refusal the computer makes is shown above the Linux firewall (it was only in the run's output); the Windows
  refusal codes have texts.
* **Coverage floors** (the critic found none), set below what was measured with the integration tests: `linuxfw` 90
  (measured 93.7), `winmod/firewall` 88 (92.7), new `agentreach` 95 (97.2). `firewallapi` and `linuxfwapi` have no tests, so
  they measure 0% and get no floor; they need their own tests first.

## Behaviour changes to know about

* A Linux `rule_remove` of a rule the connection depends on (in a closed chain) is refused with no override. The operator
  changes the policy instead.
* nftables rule ids from a list read before the upgrade have no fingerprint: removing from that list is refused with
  `rule_changed` ("read the rules again"). Reading again fixes it.
* Blocking UDP 443 (QUIC) is still allowed.
* The script creates `/run/sshd` when `sshd -T` needs it (sshd makes the same directory at start).

## Proof

Real machines (old and new script run against the live firewall, sshd and agent connections; every command that changes
anything was intercepted and printed as WOULD-RUN; staged in `/tmp/easyrmm-fwguard-*`, removed after):

* Linux test VMs 172.16.0.78 and .79 (Ubuntu 24.04, socket-activated sshd, agents connected to the host on 443):
  * old: deny out tcp 443, deny out udp 53, deny out any to the server's /24: accepted. new: refused `would_cut_agent`.
  * old: removing the established/related accept in a chain that also drops: accepted. new: refused `needed_rule`.
  * old: a stale 4-word id deleted another rule after the table was made again. new: refused `rule_changed`; the unchanged
    rule is still removable.
  * .79 with a second sshd listening on 2222 (not in `sshd -T`): old accepted "deny in tcp 2222", new refused
    `would_cut_ssh` naming 2222. Port 22 is still refused by both. A deny out tcp 443 to another network is still allowed.
* Windows 11 test machine 172.16.0.74 and the test DC 172.16.0.73 (EasyRMM, MeshAgent and EasyPatch agents installed;
  `Set-NetFirewallProfile` and `Set-NetFirewallRule` shadowed by functions that only print):
  * old `profile_set` Block: ok, no guard rules. new: six guard rules (three programs, DNS UDP and TCP, DHCP) made before the
    profile call; with the services hidden: refused `agent_not_found`, nothing changed.
  * old `rule_update` enabling a disabled outbound Block rule for `easyrmm-agent.exe` port 443: ok. new: refused
    `would_cut_agent`.
  * new `rule_delete` of a guard rule while a profile blocks outbound: refused `agent_guard_rule` (a real Block on the
    inactive Public profile, put back after).
  * one real (not shadowed) run of new `profile_set` Block on the Public profile of .74 (not the active profile) passed and
    was put back.
* The PowerShell AST check (`scripts/ci/check-winmod-ast.ps1`) passes in the PowerShell 7.5 container.

Tests (each fails without the fix): `server/internal/agentreach`, `server/internal/linuxfw/linuxfw_guard_test.go` (script
tests with fake tools and the server's `GuardRule`), `linuxfw_guard_integration_test.go` (Start refuses, sends `srv=`,
a coded refusal fails the run), `server/internal/winmod/firewall/firewall_guard_test.go`, and
`web/src/pages/devices/linuxFirewall.test.tsx`.

## Not done / not proven

* The `agent_unreachable` self-revert of `profile_set` was not run live (it needs a real cut); it is read and covered by the
  shape test only.
* `rule_update`'s check is on the computer only; the server cannot see the rule's current values.
* Group Policy's own firewall edits (`grouppolicy`) are not guarded here: they write policy, not the local store.
* The Linux guard is not run for firewalld outbound (the module does not support outbound on firewalld).
* `check-winmod-commands.ps1` needs Windows modules and was not run.
