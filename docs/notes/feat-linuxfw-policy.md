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
* LR (`internal/linuxrevert/revert.sh`) extended in three small places, restore.sh pin updated; tests in `putback_test.go`:
  `ipt.save.<cmd>` (whole `iptables-save`, put back with `iptables-restore`), `fwd.readd` (runtime additions the change
  took away), `ufw.reload` (saved ufw files go back, then `ufw reload`). They make the revert of an **undo** put back
  exactly what was there.
* Host housekeeping: after the last undo the folder `/var/lib/easyrmm-fw` goes when it is empty (`pol_persist`). Records
  in `/var/lib/easyrmm-change/<op>`: the server names the settled changes of the computer (`p-clean=<opId>`: status
  kept, reverted, undone or refused, closed at least 10 minutes ago, so the server has read the host's last word;
  `cleanWords`), and the next apply or undo removes those records (`pol_clean`; never the open one, never the one being
  made, only host state kept or reverted). `pol_clean` also runs LR's `rv_clean` (seven days). No schema change.

## How it works

* Apply order: preview checks, a dry check (`nft -c`, `iptables-restore --test`), `rv_arm` (the revert is armed and
  proven first), then the load, then a self-check (all rules present, drop last, every sshd port answers a banner). Any
  failure calls `rv_revert_now` and answers `probe_failed` or `policy_invalid`. Nothing is persisted before keep
  (`rv_keep ... pol_persist`, inside the lock).
* **nftables**: our table `inet easyrmm_fw`, tagged rules, one atomic `nft -f`. Existing allows of other tables' input
  chains are imported (tag `easyrmm:policy:keep:<id8>`); ones the form cannot copy are `unparsed` and need an
  acknowledgement; `p-drop=<id>` is the per-rule disable (the original is never deleted).
* **iptables**: allows inserted at the top of INPUT, two drops appended, tagged, one `iptables-restore --noflush` per
  family; persisted to the v4 and v6 files at keep. Rules that were there stay.
* **firewalld**: the zone already blocks, so the policy only adds (ports, rich rules for a scope, management networks
  as sources of `trusted`), at runtime; `--permanent` only at keep. An addition already there is not recorded, so a revert
  never removes what was not ours. Refused: default zone target ACCEPT (`zone_accepts`), address ranges. Ping settings are
  not applied (a warning says so). The kept additions are listed in `/var/lib/easyrmm-fw/policy.fwd` for the undo.
* **ufw** (must already be on; the wizard never turns it on): `ufw allow ... comment easyrmm-policy-<id8>` and `ufw default
  deny incoming`. ufw writes `/etc/ufw/*.rules` at once, so unlike the others "not persisted until keep" cannot hold for
  the files; the revert (tagged deletes, default back) takes it out of them again. Ping settings are not applied.
* Undo is a change of its own (module `firewall_policy_undo`). iptables saves the whole ruleset, firewalld records what it
  removes, ufw saves its files; reverting an un-kept undo puts the policy back exactly.
* iptables, firewalld and ufw refuse a second apply while a policy is on (`policy_exists`): take it away first.

## Decided in review

* **The block is SYN-only for TCP**: `tcp flags & (syn|ack) == syn drop`, then `ct state new ... udp drop`, not
  `ct state new meta l4proto { tcp, udp } drop` as the plan says. Why, as observed (`ab.sh` in two fresh namespaces: a TCP
  connection is open, then the rules load, then the client sends on it):
  * plan's rule: the session is cut (the client's send times out). Mine: the session survives.
  * In a fresh namespace nothing tracks connections (`/proc/net/nf_conntrack` does not exist) until a rule that uses `ct`
    is loaded. A connection that was open before has no conntrack entry. The policy's own `ct state established,related
    accept` turns tracking on. The next packet of the old connection is the first conntrack sees, and (default
    `nf_conntrack_tcp_loose=1`) it is picked up as a new entry in state NEW, so `ct state new ... drop` drops it. The
    server's replies never come, so the entry never becomes established, and retransmits stay NEW. That is inferred from the
    observed behaviour and the defaults; I did not read the conntrack table at the moment of the drop.
  * It is not a quirk of the namespace: it is what a host that has no firewall and no Docker looks like (a minimal server).
    A host that already tracks connections (Docker, ufw) would not show it. The session that applies the policy is such a
    connection, so the plan's rule can cut the operator off. A TCP packet without SYN opens no connection, so letting
    it through is no hole. UDP cannot be told apart this way: `ct state new` stays for UDP, and the preview warns that an
    UDP exchange started just before the change may have to repeat.
  * Tests: `TestPolicyScriptKeepsAConnectionOpenBeforeTheChange` (fails with the plan's rule).
* Undo is a change of its own, kept by a person; keeping it marks the policy undone.
* `sessions[].covered` ignores address ranges (`a-b`); a session from inside a range is reported uncovered (safe side).
* Library ICMP rules are not turned into allows: only TCP and UDP are blocked.
* The server tells the host which records to drop (`p-clean`) instead of the host guessing by age: the host cannot know
  whether the server has read a record; the server can.

## Incident and guard (read this)

* While writing the LR test `TestIptablesRevertRestoresTheSavedRuleset` I ran the **real `iptables-restore` as root in the
  dev host's own network namespace**: the stand-in set of `internal/reverttest` had no `iptables-restore`, so the
  restore.sh run by `Env.Fire` reached the real binary and replaced the host's iptables-nft filter table with the test's
  one-rule ruleset. That removed Docker's filter chains on the host (new published ports failed until the coordinator
  restarted Docker). No VM was affected.
* Prevention (`internal/reverttest`): (1) stand-ins for `iptables-restore` and `ip6tables-restore`; (2) a `Deny`
  directory is on every Env's PATH after the stand-ins, with a stub for every firewall tool (nft, ufw, firewall-cmd,
  iptables*, ip6tables*, -save, -restore, -legacy, -nft) that exits 99: a tool without a stand-in cannot reach the real
  one; (3) `Env.UseRealTools(prefix...)` lifts that only after `AssertPrivateNetns`, which compares the namespace of the
  commands run with the prefix (for example `ip netns exec lab`) with `/proc/1/ns/net` and fails the test at once if equal.
  The namespace labs call it; the ufw container test checks that the host's `docker0` is not visible. Tests:
  `internal/reverttest/guard_test.go`.

## Proven

* Namespaces with real `nft` and legacy `iptables` (`policy_netns_test.go`, `policy_ipt_test.go`, `policy_conn_test.go`,
  `policy_clean_test.go`; root needed, they skip without): preview changes nothing; the kernel blocks and allows; the
  revert puts the exact ruleset back; nothing on disk before keep; keep persists; undo, and an un-kept undo comes back
  exactly (iptables); refusals change nothing; management network; imports and per-rule disable; a connection open before
  the change survives; ping block; record cleaning; the state folder goes.
* **firewalld, 172.16.0.78** (Ubuntu 24.04, firewalld 2.1.1; it was installed but stopped, so I started it for the proof
  and stopped it again; firewalld's state was recorded first: default zone, runtime and permanent zones, services, rich
  rules, `/etc/firewalld` hashes). Apply with a 60 s window (port 22, a rich rule for 203.0.113.0/24 port 8443, a
  management source in `trusted`): preview changed nothing; apply, not kept: reverted by the timer, state identical.
  Apply, keep (`--permanent` written, `policy.fwd` made), second apply refused, undo not kept: reverted, state identical to
  the kept state; undo kept: zones, services, rich rules, sources and the default zone identical to the start. The one
  difference was files: firewalld wrote `zones/public.xml`, `trusted.xml` and their `.old` copies (the zones had no file
  before). Their content is the defaults; I removed them and reloaded to match the start exactly, then stopped
  firewalld. Records and files under `/var/lib` were removed.
* **ufw** in a privileged container with its own network namespace and a real ufw (`policy_ufw_test.go`, image
  `easyrmm-ufwtest:local` = ubuntu 24.04 + ufw, iptables, iproute2, python3; the test skips without it): preview changes
  nothing; apply (default deny, tagged rules, existing rule kept); un-kept apply reverted, files identical; keep; second
  apply refused; un-kept undo puts the policy back exactly; kept undo restores the start.
* nftables on **172.16.0.79** (earlier round): apply (60 s), a new SSH session worked, revert.
* DB: `policy_integration_test.go` (ports stored and checked, preview stored, apply armed/refused, keep, undo marks the
  policy undone, an apply without a change report fails the run). `linuxfw` coverage with the integration tag: see the
  final report.

## Not done / proof items

* ufw on a real host: the container has no systemd (stand-in systemctl), no real boot, and no second namespace to test
  that packets are blocked; a real ufw host should be proven for the persisted files across a reboot (SK proof item).
* firewalld on a real host with several zones and interfaces: only the default zone is changed; other zones that hold
  interfaces are not touched and not listed. Ping and virtual-network settings are not applied on firewalld and ufw.
* Not run: reboot and power-off across the deadline for the three new backends (LR's proof covers the timer),
  libvirt `virbr0` DHCP/DNS, sshd on 22 and 2222 on a real host, IPv6 ping, the agent package reinstalled in the window.
* The web wizard is FW4b.
