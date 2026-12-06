# feat/linux-change-revert (package LR)

Linux keep-or-revert, the safety core for the firewall wizard, foreign-rule edits, prune, sshd settings and host keys.
Base: `origin/main` (rc.21). Plan: `OWNER1205_PLAN.md` section 2.2 and package 4.

## What was built

* `internal/linuxrevert/revert.sh`: one POSIX sh library (shellcheck `-s sh`, parses under dash, bash and busybox).
  * `rv_arm OP MODULE SECONDS KIND [FILE...]`: saves the files (absent files as "absent", SHA-256 each) and the kind's
    runtime state, writes `restore.sh` (library plus one call), proves it with `restore.sh --probe`, writes the
    service and timer (`OnCalendar` UTC deadline, `OnActiveSec`, `Persistent=true`, `AccuracySec=1s`, `After=` the
    firewall and ssh units), enables the timer and checks `systemctl list-timers`. Any failure removes everything again
    and answers `revert_unavailable`; nothing has changed by then.
  * `rv_keep OP [PERSIST...]`: under the lock; sets `kept`, removes the units, runs PERSIST while the lock is held,
    removes `current`. A change already reverted answers `already_reverted`; a late second keep answers `kept`.
  * `rv_revert_now OP` (starts the change's own service, so the revert survives the caller), `rv_status`, `rv_clean`
    (records older than 7 days), `rv_busy` (no lock; the one-line check every writing module makes), `rv_put` and
    `rv_record` (the caller saves what it is about to change).
  * Restore per kind: `fw-nft` (our table back from its saved text in one atomic `nft -f`, or deleted), `fw-ipt` (tagged
    rules deleted, policies and chains put back, a persistence file restored only if it now holds the tag),
    `fw-ufw` (tagged rules deleted highest first, default and active state back), `fw-firewalld` (recorded additions
    removed, runtime and permanent, targets back and one reload), `fw-rule` (nft by neighbour text and handle, iptables by
    position), `sshd` (files back, `sshd -t`, `semanage port -d`, `restorecon`, restart of `ssh.socket` only when the
    ports the change set differ from the saved ones, reload of the service only when active, then an SSH banner on every
    port from `sshd -T`). Every kind reads back; a failure ends as `revert_failed` with the reasons in `result`.
  * One open change per computer: `current` plus `flock` on `/var/lib/easyrmm-change/.lock`. A second `rv_arm` answers
    `revert_pending`. Keep and the timer take the same lock, so they cannot both win (tested 12 times concurrently).
    `rv_busy` treats `arming` as busy for two minutes only, so a crash mid-arm cannot block a computer for good.
* `internal/linuxrevert/linuxrevert.go`: embed, `Script(body)` (writes the library to a temp file, sources it, runs
  the body), `RestoreText(opID)`, `BusyFunc()`, `ParseResult`. restore.sh's SHA-256 is pinned in the tests.
* `internal/reverttest`: stand-ins for systemctl, systemd-detect-virt, nft, iptables (and ip6tables, -save), ufw,
  firewall-cmd, sshd, nc, semanage, restorecon, selinuxenabled, bash (absent on purpose); `Env` runs scripts and
  `restore.sh` in a temporary root.
* `internal/vmtest`: `PowerOff(ctx, d)` (clean poweroff, stays off for d, disk kept) and `Start(ctx)`; `start` now
  ends in a shared `launch`. `internal/linuxrevert/linuxrevert_vm_test.go` (build tag `vm`) arms a harmless file
  change and checks: nobody keeps it, a restart inside the window, off across the deadline. Added to `VM_PACKAGES`.
* `server/internal/jobs/hardening/linux.sh`: a byte-identical copy of `rv_busy` (a test compares it) and one check in
  `change_all`: apply and undo refuse with `revert_pending` before they create anything. Container test
  `scriptChangeOpen` added to the hardening suite.
* CI: `check-coverage.sh` floor `internal/linuxrevert 85` (measured 94.7); `revert.sh` added to the shellcheck list.

## Proven where

* Unit and stand-in tests (`go test ./internal/linuxrevert/`): arm, keep, revert, race of keep and timer, lock held,
  tampered saved copy, every kind, SELinux, socket-activated sshd, a refused arm leaves nothing, restart mid-revert.
* Hardening refusal: run by hand in the `easyrmm-libtest-debian` container (refused while armed, nothing created;
  runs once `kept`). The container suite `scriptChangeOpen` was written but not run as a whole (long).
* Real machines (user rmmtest; own units, harmless changes, all removed afterwards):
  * 172.16.0.78 (Ubuntu 24.04, systemd 255): an `fw-nft` change (a hook-less table in `inet easyrmm_fw` and a file)
    was reverted by the timer 60 s later with nothing else running; the table and file were gone, units and stamp
    removed. Keep with a persist command kept the table and file. `rv_revert_now` ran through the service. A second
    arm answered `revert_pending`; keep after revert answered `already_reverted`.
  * 172.16.0.79: an `fw-ipt` change (a test file that leaked the change's tag) with a reboot inside the window: still
    `armed` after boot, the timer listed again, reverted at the deadline, file restored. Second run with a 20 s
    window and an immediate reboot: reverted after boot.
  * Not proven on a real machine: a real power-off across the deadline (the VMs are on vSphere; the vmtest case is
    written but QEMU here has no KVM and it was not run), RHEL family with SELinux enforcing, firewalld, ufw, real
    iptables persistence files, real nft rule edits. These are proven against stand-ins only.

## Decided in review

* Public functions end with `RV_RESULT <code> [detail]` and a Go parser; callers branch on the code.
* The library reaches `restore.sh` through `RV_LIB` (the file the library was sourced from). `linuxrevert.Script`
  sets it up, so FW2 and S1b must wrap their script with it (or set `RV_LIB` themselves).
* Window 20 to 3600 seconds in the library; the 5 to 30 minute rule is the caller's.
* The records the callers make through `rv_put` and `rv_record` are listed at the top of `revert.sh`.
* `rv_keep` runs the persist command inside the lock; a failing persist still keeps and answers `kept persist_failed`.
* No lock for `rv_busy`: a read that may be a moment late is safe, since the writers also take the lock to arm.
* nftables: the saved table text comes from `nft list table inet easyrmm_fw`, and restore replays only that table.

## Not done

* No Go wrapper that runs the functions on a host (FW2 and S1b call them from their own scripts).
* Hardening still has its own lock; a firewall arm does not check whether hardening runs (the plan only asks for
  the hardening busy check).
* `firewall-offline-cmd` is used only when `firewall-cmd` is not running.
* The plan's Rocky 9 / Debian 12 vmtest run was not executed here (no KVM).
