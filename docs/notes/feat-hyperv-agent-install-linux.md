# feat/hyperv-agent-install-linux: WP-A7, the one-click "Install EasyRMM agent" into a Linux Hyper-V VM (SSH from the host's agent)

Base: origin/feat/hyperv-agent-install (WP-A6, 0b412e6c). Migration prefix 97300 was reserved; this slice needs **no migration**: the A6 table already
allows `os = 'linux'` and the detail keys `address`, `port` and `hostKeyFingerprint`. No file in `server/migrations` changed.

## What was built

- **`agent/hvssh/`** (new, Go, `golang.org/x/crypto/ssh`, no `ssh.exe`), four native actions of the host's agent (Windows hosts only, registered next to
  the relay's in `agent/cmd/easyrmm-agent/hvrelay.go`):
  - `hyperv.vm_agent_ssh_probe`: proves the address, opens SSH, reads the server's banner and host key, and **stops before any credential**
    (the host-key callback ends the handshake). It returns the SHA-256 fingerprint the operator confirms.
  - `hyperv.vm_agent_ssh_preflight`: logs in (password, key, or both), finds how the account gets root, and checks systemd, no agent, curl or wget
    (curl only with a pin), and the guest's way to the server (curl or wget exit status mapped to `guest_no_dns`, `guest_no_route`,
    `guest_tls_refused`, `guest_proxy_required`).
  - `hyperv.vm_agent_install_ssh_start`: checks again, then writes `/run/easyrmm-install-<id8>.sh`, a timer that removes both after 35 minutes, the
    token file **last**, and starts a transient unit `easyrmm-install-<id8>` (`RuntimeMaxSec=1800`) that outlives the SSH session. The script reads
    the token file and deletes it first, keeps the token only in its own environment, downloads the server's own `install.sh` (with the public-key pin
    when the address has one) and runs it.
  - `hyperv.vm_agent_ssh_cleanup`: stops and resets only this install's units and removes only its two files, by install ID. It never names the agent.
- **The address rules are the relay's, in one place.** `hvrelay.AuthorizeGuest` and `hvrelay.Recheck` run before the dial and after connect (host's own,
  loopback, metadata, the server's addresses refused; the address must belong to this VM on a switch the host is on; the console's port 2179 refused;
  a literal address only). The one dial is `hvrelay.DialLiteral` (new exported wrapper). A test fails the build on any resolver, listener, `ssh.Dial`,
  `net/http`, `os/exec` or dial of its own in the package.
- **Host key:** pinned from the probe, shown to the operator with where to check it (the VM's console, `ssh-keygen -lf`), and a tick "I checked this
  fingerprint". The check, install and clean-up send nothing until the key matches; a different key is `host_key_changed` and no credential was offered
  (the key is checked before authentication starts; a test counts the authentication attempts).
- **Secrets:** a password, key, passphrase, sudo password and the token travel only as SSH data. sudo reads its password from standard input
  (`sudo -k -S -p ''`, one line, then the payload is the command's own); a guest that needs none (root, or NOPASSWD) is told apart first and gets no
  password line. No secret is in any command line (an AST test builds the rule on `runIn`, `elevated` and `writeRoot` arguments). Errors never carry a
  library message: results hold only a contract code and its fixed sentence; the log carries only names and text that went through the scrubber (user,
  password, key text and its decoded lines, passphrase, sudo password, token). A test feeds the scrubber every one of them.
- **Plain messages:** wrong login is `guest_auth_failed`; wrong sudo password is the new `sudo_password_wrong`; no sudo is `no_sudo`; a key that cannot
  be read is the new `ssh_key_invalid`; nothing on SSH is the new `ssh_unreachable`. They are in `contract.json` and regenerated.
- **Server** (`agentinstall`, `hypervapi`, `winmod/hyperv/install/linux.go`): `ProbeSSH`; `Check`, `Install` and `Cleanup` take an OS and an `SSH`
  value; the check must be a green **Linux** check of this VM (and a Windows check never starts a Linux install); the row keeps the address, port and
  confirmed key (not secrets) so a clean-up goes to the same machine with the same key whatever the request says; `OnResult` follows the two new native
  results. New route `POST .../agent-install/ssh-probe`. The four actions are native catalog entries (permission `hyperv.manage`; the start and clean-up
  are destructive: VM name typed and step-up). The server hands the guest curl's pin: `agentinstall.Address.CurlPin` is `agentapi.Address.Pin`
  (the Windows `KeyPin` is a different digest and is not used for Linux).
- **The dialog:** one dialog and one menu line. The guest's own report (or the person) picks Windows or Linux; Linux adds the address (the host-proved
  ones are offered), the port, "Read the SSH key" with the fingerprint and tick, password or private key (sent as base64: a parameter holds no line
  break), key passphrase and sudo password. Clean up has Linux fields. A hostile banner is shown as text.
- **CI:** `backend-tests.yml` has a step that runs the container test.

## Departures from the plan (decided in review)

1. **No Hyper-V journal entry for the Linux install.** The A6 journal entry is written by the host's PowerShell runner; a native Go handler is not
   that runner. The guards that matter do not need it: an open install row already blocks the VM's `vm_busy`, the blockers query and the
   `agent_install_running` guard on shutdown, restart, save, turn off, reset and delete (all from A6, all by the install row). A host agent that dies
   mid-start leaves an install in `starting`, which the watcher ends in 5 minutes; the guest's own timer removes what was written.
2. **The Linux check is its own native action** (`vm_agent_ssh_preflight`), not `vm_agent_preflight` with SSH parameters: the SSH client is Go, and a
   script cannot run it. The contract's `vm_agent_preflight` lost the SSH parameters it had been given, and the probe lost `sshBanner` and `sshHostKey`
   (dead fields; the SSH probe is its own action, `vm_agent_ssh_probe`). `ProbeResult` lost the same two fields.
3. **No progress for a Linux guest.** There is no key-value daemon to rely on (Hyper-V tools may be absent), so the install is judged by the enrollment
   within ten minutes, as an unknown-progress Windows install is. The watcher's status read still runs and still ends the install when the VM stops.
4. **The sudo failure is told by sudo's own text** (`LC_ALL=C`: "incorrect password", "try again", "no password was provided"), since sudo has no
   different exit status for the two. This is the one place a message decides. The container test runs both cases against the real sudo of Debian 12
   and Rocky Linux 9.
5. **Encrypted private keys are supported through a passphrase** (`sshKeyPassphrase`), which the brief did not list.
6. The check and the install log in separately, so the host key is verified again at install time even if the operator waited.

## Proven where

- **Go unit, in process** (`agent/hvssh`, 93.7 percent, race detector clean): an in-process SSH server with a fake guest shell proves the pinned key,
  `host_key_changed` (with zero authentication attempts), wrong password, wrong sudo password, no sudo, the login password as the sudo default, root,
  NOPASSWD, key auth (plain, encrypted, wrong passphrase, unreadable, unknown key), every red step and its code, wget alone and wget with a pin, the
  install's file order (script, timer, token, unit) with the token file written last and the secrets only on standard input, a failed start removing
  the files, the clean-up touching only its own install, 16 refusals of the address rules before any dial, no resolver, bad parameters, a connection
  that breaks mid-action, full SSH slots, and the scrub of every secret from every result.
- **Container test of the real flow** (`agent/hvssh/container_test.go`, `HVSSH_CONTAINERS=1`, Docker; containers `a7-hvssh-*`, removed by the test):
  a Debian 12 and a Rocky Linux 9 machine that boot systemd and run sshd and real sudo. The host agent's real code logs in, checks, and installs; the
  machine runs the server's **real `install.sh` template** against a stand-in server (TLS with a pin, the token header checked, a stand-in agent
  program). Proven on both: the probe's key is one of the machine's host keys; wrong login, another key, wrong sudo password, an account with no
  sudo; no route, no DNS, a wrong pin and no pin (each the right code); key auth; the install runs install.sh from a unit after the session ended,
  the agent program gets the token in its environment and not its command line, the token file and script are gone, and no secret is readable
  afterwards in the journal, any log or any process list; a second check says `already_installed`; the clean-up removes only the named install's files
  and failed unit and leaves another install's file and the agent; sudo with no password installs with none sent. The container run is in
  `backend-tests.yml`.
- **Go integration (PostgreSQL 18.7 in a container `a7-hvinstall-pg`, removed after):** the Linux cases in `agentinstall` (probe, check, install,
  OS matching, failed starts, clean-up with the install's own address and key, options) and the routes (`TestInstallRoutesLinux`: no secret in any
  answer, row or audit entry).
- **Web:** vitest (the Linux form from the hint, the key and the tick gating Check, the check and install bodies, a hostile banner as text, the clean-up),
  `tsc`.

## Not done, and what the real-machine proofs must show

- On HV1 with a real Linux guest (Ubuntu or Debian on an internal switch): the probe's `verifiedAddresses` giving the address to type; the host's real
  neighbor table passing `AuthorizeGuest` for a real guest; a real cut of the agent mid-install (the unit finishes by itself); the cloud-init case where
  the fingerprint is read from the first-boot log; SELinux enforcing on a Rocky guest (the container has none: `systemd-run` from a sudo session
  and the `/run` files are the places it could refuse); a guest whose login shell is not sh-compatible (not supported).
- Windows: `GOOS=windows go vet ./agent/...` passes; the agent's SSH natives are registered only on a Windows computer.
- The summary row of the VM and the Tasks rows for installs remain A6's follow-up.
