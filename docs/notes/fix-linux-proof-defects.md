# fix/linux-proof-defects

Three defects from the Ubuntu 24.04 proof of 1.0.0-rc.15.

## For the changelog
* A new device now queues the EasyPatch agent install when it enrolls, by a
  site token or by approval, on Windows and Linux alike, whether or not the
  organization has automatic installs. The install waits for the device's
  first inventory. (ADR-0096 amended.) `install.sh` and `install.ps1` are
  unchanged: neither ever installed the second agent; on Windows the sweep
  did it, and only for organizations with automatic installs, so Windows had
  the same gap.
* Removing a ufw rule in the Linux firewall module removes its IPv6 twin too,
  and the list shows the pair as one rule. (ADR-0090 amended.)
* The Linux firewall module has its own nftables table, `inet easyrmm_fw`,
  and its own boot unit, `easyrmm-fw-rules.service`. Hardening keeps
  `inet easyrmm`, so its undo no longer deletes the module's rules. On
  computers that ran rc.15, the module's rules move out of `inet easyrmm` the
  next time the module runs; nothing is lost if the move fails. (ADR-0090 and
  ADR-0051 amended.)

## Proven where
* Go tests: `server/internal/linuxfw` (fake ufw/nft: pair listed once, both
  lines removed highest first, a v6-only line removed alone, migration moves
  only tagged rules, keeps hardening's table, drops an empty old table, keeps
  everything when the load fails, new rules go to `easyrmm_fw`).
* PostgreSQL integration tests: `agents` (token and approval enrollment queue
  the install; no patching organization, Quick Assist and 386 do not),
  `easypatch` (a queued install waits for the first inventory, then sends).
* Real machine, `easyrmm-test-linux-b` (Ubuntu 24.04, nft and ufw): the real
  script moved a tagged rule from `inet easyrmm` to `inet easyrmm_fw` and left
  the other rule; with ufw active, add 8082 made v4 and v6 lines, the list
  showed one, remove deleted both. VM restored (ufw off, rule and tables gone,
  staging removed).

## Not done / for the owner
* With hardening's firewall on, an `accept` from the module does not open a
  port hardening drops (two base chains; already true of any other table,
  ADR-0090). Before, the shared table let it. Use hardening's own port list.
* The patching install was not run end to end on a real computer (needs a
  server upgrade). `auto_install` still governs only the sweep's retries and
  reinstalls; a failed first install is not retried unless it is on (Repair
  does it).
* `install.sh`'s first-install message does not mention the second agent.
* A computer that enrolled in an organization with no patching organization
  gets no queued install; the sweep does not cover it either when automatic
  installs are off.
