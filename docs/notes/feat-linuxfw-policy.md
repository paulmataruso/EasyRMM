# feat/linuxfw-policy (FW3L): the Linux firewall wizard

Base: `feat/linuxfw-rules` 08a5adee, with `feat/fw-policy-api` (FW3S) merged. Plan: section 3.6 and package 14.

## Built

* `server/internal/linuxfw/policy.sh`: the host part. It is text inside `linuxfw.sh` (at the `# @@POLICY@@` line;
  `fullScript()` joins them) and uses that script's helpers. Actions: `policy_ports`, `policy_preview`, `policy_apply`,
  `policy_undo`, `policy_keep`, `policy_revert`, `policy_status`. Words are `p-*` so they never collide with FW2's.
* `server/internal/linuxfw/policy.go`: `Service.RegisterPolicy` (called from `app.go`). It implements
  `fwpolicy.Backend`, registers the modules `firewall_policy` and `firewall_policy_undo` with `changes`, gates
  `policy_apply` and `policy_undo`, and settles every result (`recordPolicy`). The policy actions are not in `actions`,
  so `Start` cannot run them: they go through fwpolicy (preview first) and the changes (keep, revert).
* Migration `99800_linux_firewall_policy.sql`: `linux_firewall_snapshots.ssh_ports`. The wizard builds its ssh rule on
  the ports the computer reported (`policy_ports`, started by `Backend.Ports` when none are known; the first preview then
  answers `ports_unknown` and a retry works). It never uses 22 as a guess.
* Hunks in shared files: `linuxfw.sh` (marker, action whitelist, `read_args` default branch, `nft_migrate` skipped for
  policy actions, dispatch), `linuxfw.go` (`Result.Policy`, `jobPayload` fields, one `record` dispatch, `ParseResult`
  accepts policy actions, `scriptWithRevert` uses `fullScript`), `app.go` (one line).

## How it works (nftables and iptables)

* Apply order: preview checks, `nft -c` / `iptables-restore --test`, `rv_arm` (the revert is armed and proven first),
  then one atomic load (`nft -f` batch, `iptables-restore --noflush` per family), then a self-check (all rules present,
  drop last, every sshd port answers a banner). Any failure calls `rv_revert_now` and answers `probe_failed` or
  `policy_invalid`.
* Nothing is persisted before keep. `policy_keep` runs `rv_keep ... pol_persist` (nft file and boot unit, or the
  iptables v4 and v6 files) inside the lock, and writes `/var/lib/easyrmm-fw/policy.json`.
* nftables: the policy lives in `inet easyrmm_fw` `input`, tagged `easyrmm:policy:<id8>`. Existing allows of other
  tables' input chains are imported, tagged `easyrmm:policy:keep:<id8>`. Ones the form cannot copy (sets, maps, jumps)
  are listed in `unparsed` and apply needs each acknowledged. `p-drop=<id>` is the per-rule disable: it is not
  imported, never deleted from its own table. SSH, agent and live-session rules are listed as not offered and always
  imported.
* iptables: allows inserted at the top of INPUT in order, two drops appended, all tagged. Rules that were there stay.
* Refusals on the host: `container`, `revert_unavailable`, `revert_pending`, `managed_elsewhere` (a subset of
  hardening's list: hardening's own table or file, CSF, Proxmox, Kubernetes node, CrowdSec bouncer),
  `no_firewall_tool`, `no_way_in`, `policy_exists` (iptables), `backend_not_supported`.

## Decided in review

* **The block is SYN-only for TCP**: `tcp flags & (syn|ack) == syn drop`, then `ct state new` for UDP, not
  `ct state new meta l4proto {tcp, udp} drop` as the plan says. On a computer that tracked no connections before the
  policy, a session open before the change (the one applying it) looks `new` to conntrack and the plan's rule cut it.
  The test `TestPolicyScriptKeepsAConnectionOpenBeforeTheChange` fails with the plan's rule.
* Undo is a change of its own (module `firewall_policy_undo`), kept by a person; keeping it marks the policy undone.
* A policy that is on blocks a second apply on iptables (`policy_exists`): LR's `fw-ipt` revert deletes by tag.
* `sessions[].covered` ignores address ranges (`a-b`); a session from inside a range is reported uncovered (safe side).
* Library ICMP rules are not turned into allows: only TCP and UDP are blocked.

## Proven

* Real `nft` and legacy `iptables` in two network namespaces joined by a veth pair (`policy_netns_test.go`,
  `policy_ipt_test.go`, `policy_conn_test.go`; they need root and skip without it): preview changes nothing; blocked
  port blocked by the kernel, ssh open; the revert puts the exact ruleset back; nothing on disk before keep; keep
  persists; undo; refusals change nothing; management network; imports and per-rule disable (the original rule is never
  removed); a connection open before the change survives; ping block.
* Real machine, 172.16.0.79 (Ubuntu 24.04, nftables): preview with no refusals, apply (60 s window, ssh from anywhere):
  rules in place with the drop last, a new SSH session worked, `policy_revert` put the table back, no timer or record
  left (cleaned). 172.16.0.78 is firewalld: preview refuses `backend_not_supported`, nothing changed.
* Go: `policy_test.go` (script parses, actions not startable, `ParseResult`, argument words).

## Not done

* **ufw and firewalld** are refused (`backend_not_supported`). There is no ufw or firewalld here to test against, and
  an untested write path on a safety feature was worse than a clear refusal. The revert kinds for both exist in LR.
* **An un-kept undo on iptables** leaves the policy off (LR's revert cannot re-add deleted rules): the open direction.
  Follow-up: an LR "put back" file for `fw-ipt`.
* No DB integration test of `recordPolicy` and `Backend` (`jobs` result path): the integrator's integration run
  covers `fwpolicy`; a `linuxfw` one for settle, keep of the undo and `storeSSHPorts` is still to write.
* Not run: reboot and power-off cases (LR's proof covers the timer), libvirt `virbr0` DHCP/DNS, sshd on 22 and 2222,
  IPv6 ping, the agent package reinstalled in the window. The preview finds bridges by listener and has no test on a
  real libvirt host.
* The web wizard is FW4b.
