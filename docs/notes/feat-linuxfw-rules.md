# feat/linuxfw-rules (package FW2): Linux firewall rules

Base: `int/owner1205` at 0cb8a61c. Migration prefix `99500`. Plan: section 3.3, 3.4, 2.4 and section 6 item 8.

## What was built

* **Rule v2** (`server/internal/linuxfw/linuxfw.go`): `Rule` gains `family`, `interface`, `service`, `icmpType`; protocols
  `icmp` and `icmpv6`; the ufw action `limit`. `Check` knows which backend has which field (interface not on firewalld, ICMP
  not on ufw, services only on ufw and firewalld, limit only on ufw, a firewalld ICMP rule names its type). The template
  word and the script's `rule_key` keep their old form when the new fields are empty (pinned by a test).
* **Listing** (`parse.go`): every listed rule carries `editable`, `fields` (the rule as the form shows it), `why` (when it
  cannot) and `owner` (`easyrmm`, `policy`, `other`). Worked out on read from the raw text, for all four backends. A rule
  the form cannot show faithfully (sets of ports, rate limits, connection state, chains other than input and output, log
  statements) is not editable and says why. Tested on 30 rules captured from real computers
  (`testdata/real_rules.tsv`) and a table of edge cases.
* **Drop-downs from the computer**: the `rules` result carries `zones` (default marked), `services` (firewalld services,
  or ufw profiles) and `interfaces` (name, state, addresses); stored in `linux_firewall_snapshots` (migration 99500) and
  returned by `GET .../firewall/linux/rules`.
* **Replace**: `PUT /api/v1/devices/{id}/firewall/linux/rules/{ruleId}` (step-up, typed computer name, body
  `{confirm, opId?, rule}`) and the script action `rule_replace`. nftables: `nft replace rule ... handle` after the handle's
  text is checked again. iptables: `-R CHAIN n`, n found again by exact text, same IP version and chain. ufw: insert at the
  old number, then delete the old rule and its IPv6 twin. firewalld: add, then remove, runtime and permanent.
  The server refuses a replace of a rule the list says is not editable (`not_editable`) and one that changes nothing.
* **Safety**
  * Every write script runs under `linuxrevert.Script` (the library is there for every run). Every write checks
    `rv_busy` first (`revert_pending`); `nft_migrate` is skipped while a change is open.
  * A remove or replace of a rule EasyRMM did not add (`owner` other, or a rule the list does not show) opens a 3-minute
    `roundtrip` change (module `linux_firewall_rule`): the host arms the revert (kind `fw-rule`) before anything changes,
    saves the rule and its place, and persists nothing until the keep. The server keeps it when the keep job completes a
    round trip. A refusal on the host (`needed_rule`, `would_cut_agent`, `revert_pending`, ...) settles the change as
    `refused`, so the computer is not held shut.
  * Prune moved onto `linuxrevert` (module `linux_firewall_prune`, kind `fw-prune`, armed before anything is removed; it
    persists nothing until kept). The old `/var/lib/easyrmm-fw` revert, `revert-token` and `mode=keep` are gone; the API's
    `template/keep` finds the open prune change and goes through `changes.Keep`.
  * `change_keep`, `change_revert`, `change_status` are script actions (the module's keep/revert/status builders).
  * IPv6 iptables rules are saved with the IPv4 ones (m1). firewalld edits compare the running and saved layers and refuse
    `runtime_differs` (M20).
  * rc.21 guards intact and tested: `would_cut_agent` (now also: a deny of everything on an interface), `rule_changed`,
    `needed_rule`, the real sshd ports (`ssh_ports`), `would_cut_ssh` (now also a deny of the ssh service or OpenSSH
    profile). `limit` counts as an allow for the guards. A replace of a needed rule is allowed only when the new rule is an
    allow that still covers the same SSH port or agent port and the same peers (`needed_ok`).
* **Registration**: `Service.RegisterChanges` registers the writes (`rule_add`, `rule_remove`, `rule_replace`,
  `template_apply` apply and prune) with the device-changes gate and the two modules. One line in `app.go`.
* **Library test** (`fwcatalog`): the ICMP check now goes through `linuxfw.Rule` with its ICMP type on nftables,
  iptables and firewalld, and refuses an unknown type.
* **Library `internal/linuxrevert/revert.sh`** (LR's file; the only edits): kind `fw-prune`; `fw-rule` engines `ufw` and
  `fwd` (files go back, then the firewall reloads); the restore pin was updated. `internal/reverttest/fakes/iptables`
  accepts `-w`.

## Proven, and where

* Unit and sandbox tests (`go test ./server/internal/linuxfw/ ./internal/linuxrevert/ ./server/internal/fwcatalog/`):
  field validity per backend, old keys unchanged, parse of real outputs, script words per backend, replace per backend,
  stale fingerprint `rule_changed`, layers differ, needed-rule replace, prune armed first and kept by `change_keep`, a
  write while a change is open refused, the library's new kinds.
* PostgreSQL integration (`-tags integration`): the change opens in the creating transaction, writes wait for it, a host
  refusal closes it, keep and revert and status jobs, prune and keep through `changes`.
* **Real computers** (the script as the server sends it, library included, run over SSH as root):
  * .79 Ubuntu 24.04, nftables: add with interface; replace in place; a foreign table's rule replaced under a 20 s change
    and put back by the systemd timer; removal then revert-now; removal then keep (and a second keep answers `kept`); a
    write while armed `revert_pending`; prune armed and put back by the timer.
  * .79 ufw (enabled with `default allow incoming` and an ssh allow, then reset): add with interface, address, limit,
    IPv6-only, outbound; replace at the same number; foreign replace and revert-now; foreign removal put back by the timer.
  * .78 firewalld (started for the proof, stopped after): zones, 245 services, interfaces; port, rich, service, ICMP rules;
    replace; a change reverted; `runtime_differs` for a rule only in the running layer.
  * iptables-legacy 1.8.11 in a throw-away network namespace (fake `systemctl`, temp change folder): add with interface,
    ICMP, IPv6-only; replace of our rule and of a foreign one (stays untagged); foreign replace and remove with revert, the
    runner fired by hand, keep; needed-rule refusal; narrowing the SSH allow accepted, turning it into a deny refused; a
    prune armed and put back by its runner.
  * Cleaned afterwards: ufw reset and disabled, firewalld stopped and its zone file removed, test tables and change
    folders removed, no unit left. The two VMs' original nftables tables are unchanged.

## Decided in review

* ufw and firewalld rules carry no EasyRMM tag, so every remove or replace of one is a foreign-rule change (3 minutes,
  round trip). nftables and iptables rules keep the tag; a foreign rule that is replaced stays foreign (no tag added).
* A refused host result for a change the server already opened settles the change as `refused` and the run succeeds with
  the reason in the change (a failed run would roll the settle back).
* Replace of a rule the list shows as not editable is refused by the server; the plan's raw edit is FW5.
* `limit` counts as an allow for the guards; a rule for everything on a non-loopback interface with no address is refused
  as cutting the agent.

## Not done, and why

* **vmtest files** (`linuxfw_vm_test.go`): no KVM here; the four-backend proofs above ran on the shared VMs instead.
  RHEL, SELinux and Rocky 9 firewalld were not run.
* **Power-off across the deadline** and the container hardening suite: not run.
* **Quick lane** for the keep and revert jobs: native script jobs have no quick lane yet (WP-M1). The jobs are ordinary.
* **Typed confirm on remove**: `rule_remove` keeps its present contract (no confirm) until the console builder (FW4a) is
  ready; replace has the typed name and step-up. Add both to remove when the console sends them.
* **API handler tests** for `linuxfwapi` (no floor exists for it yet).
* Web types and the console are FW4a's.
* A script death between the replace and the recording of the new rule's text (a window of two commands) would leave
  the new rule beside the old one after a revert.
* Foreign nftables edits are not persisted to the administrator's own config files, by design (the keep persists only our
  own table); a reload of their service puts their version back.
