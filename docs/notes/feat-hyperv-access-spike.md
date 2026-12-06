# feat/hyperv-access-spike: A-S, the Spike (step 4a of the Hyper-V access plan)

Branch `feat/hyperv-access-spike`, from `origin/int/hyperv` (0ce27ea4). Plan: `lp/HYPERV_ACCESS_PLAN.md` rev 2, section 13.1.
Run on 2026-12-06 against the test host HV1 (`easyrmm-test-hyperv`, EASYRMM-HV, 172.16.0.85) and a scratch Docker
stack on the dev machine. Nothing here touched the owner's host, ad-certserver, Proxmox, or any real server.

## What is in the branch

- `testdata/spike/sa8/`: the S-A8 proof tool (Go SSH client; built for Windows and run on HV1 against the Linux guest).
- `testdata/spike/fwd/`: a 90-line TCP forwarder with a source allow-list and a self-exit timer. It stood in for the
  relay agent on HV1 (run as SYSTEM) and for the server's one-shot listener on the dev machine.
- `testdata/spike/fixtures/`: real read-only captures (S-A12), see below.
- This note. No product code, no migrations, no ADR edits (the integrator folds the changes below into ADR-0104).

## Result table

| # | Result | Evidence (short) |
|---|---|---|
| S-A8 | PASS | Go `x/crypto/ssh`, host key pinned before any credential; sudo password and then the script or token on **stdin** (`sudo -S -p ''`), token file mode 0600 in `/run`, `systemd-run --unit ... RuntimeMaxSec` outlives the SSH session. No secret in `/proc/*/cmdline`, journal, `auth.log`, history. **No KVP daemon** in the Ubuntu cloud image. Fallback (file delivery) not needed. |
| S-A12 | PASS | Real fixtures captured: Windows guest (KVP ok) and Linux guest (no daemon), see below. |
| S-A1 | PASS | VMMS listens on 2179; the role's own firewall rule already allows it from any address (no temporary rule was needed). TLS then CredSSP (HYBRID) after the pre-connection PDU. Details below. |
| S-A11 | PASS | SYSTEM forwarder on HV1 to `127.0.0.1:2179`, guacd behind it: console shown. Local, domain, any host name in the SPN position: all work (NTLM). |
| S-A2 | PASS | guacd 1.6.0 shows the VM for a Hyper-V Administrators-only account; an ordinary user is refused; a VM with no NIC works. Fallback (IronRDP) not needed. |
| S-A3 | PASS (with a host setting) | `;EnhancedMode=1` works on a Windows guest when the **host** has enhanced session mode on (off by default). |
| S-A6 | PASS, with 3 gaps | PowerShell Direct as SYSTEM is elevated for a local non-built-in admin and for the built-in Administrator. Domain-joined guest, Windows 10/11 guest: not tested (no DC route, no image). |
| S-A7 | PASS, plan changes | A SYSTEM task in the guest writes a value; the host reads it with no guest credential in about 1 s. Only **values directly under** `...\Virtual Machine\Guest` are exported (a subkey is not). |
| S-A9 | PASS | MAC to address via the host neighbour table works for Linux (no KVP) and for a Windows guest that drops ICMP. A private switch gives no host interface. |
| S-A5 | PASS | guacd to a guest through the bridge and a relay, NLA required; non-NLA is refused. |
| S-A4 | PASS (one extra flag) | guacd on an `internal: true` bridge reaches a listener on the bridge gateway address; cannot reach the LAN or the internet. The hardened container needs a writable `/home/guacd` (tmpfs). |
| S-A10 | PASS, documented risk | guacd's only listener is 4822 on 0.0.0.0. guacd has no Unix-socket option (flags: `-b -l -p -L -C -K -f -v`). |

No spike needed its fallback.

## What changes in the plan (for the integrator, ADR-0104 and the packages)

1. **Console security layer (S-A1/S-A2).** VMMS wants the pre-connection PDU first, no X.224 negotiation, then TLS and
   **CredSSP without early user authorization**. In guacd that is `security=vmconnect`. FreeRDP's default for a
   forced NLA, `HYBRID_EX`, **hangs** (no early-auth result is sent); `/sec:nla` works. Any code that builds its own
   FreeRDP settings must disable the extended security. The certificate is self-signed (CN = host FQDN) and the
   fingerprint is stable; the plan's "ignore the certificate" is acceptable only because the relay is loopback on the host.
2. **Pre-connection string (S-A1).** MS-RDPEPCB version 2 PDU, UTF-16LE, the VM GUID. Case does not matter; **braces,
   the VM name and a wrong GUID make VMMS close the connection** with no message. `;EnhancedMode=1` is a suffix of that
   string (see 5).
3. **Accepted states (S-A1), goes into the contract note.** Running: yes. **Paused: yes** (frozen screen). **Saved: no. Off: no**
   (silent close, `vm_not_running`). A **second console on the same VM takes it over**: the first session gets
   "RPC initiated disconnect". The UI must say "opening this will disconnect the other console".
4. **Errors guacd gives us (S-A2).** wrong password: `Authentication failure (769)`; ordinary user (no Hyper-V
   rights): `Forcibly disconnected (523)`; bad pre-connection string or non-running VM: `Security negotiation failed (769)`;
   host unreachable: `Connection failed (519)`. Map these to `host_auth_failed`, `host_not_authorised`, `vm_not_running`, `no_host_path`.
5. **Enhanced mode (S-A3).** Needs `Set-VMHost -EnableEnhancedSessionMode $true`; with it off, a pre-connection string with
   the suffix is **dropped silently**, so `console_info` must report the setting and the checkbox must be hidden when off.
   CredSSP still authenticates the **host** account; the guest then shows its own sign-in screen, so no guest credential
   passes through the relay. The guest follows the client size (a 1280x720 request gave 1280x720; basic mode stayed 1024x768).
   On a Linux guest the suffix falls back to a basic session. Clipboard in enhanced mode was **not** tested.
6. **Firewall (S-A1).** The Hyper-V role enables `Hyper-V (REMOTE_DESKTOP_TCP_IN)` for 2179 with `RemoteAddress=Any`, all
   profiles. So the `.rdp` file works from anywhere the network lets it through, and `console_info` should read that
   rule's remote scope. The plan's "temporary rule" for S-A1 was not needed; HV1's firewall hash is identical before and after.
7. **Relay topology (S-A11/S-A4).** A SYSTEM process dialling `127.0.0.1:2179` is accepted with a local account and with a
   domain account (Administrator of the test domain, via NTLM pass-through). The name guacd dials (here the bridge
   gateway address) does not have to match anything. Kerberos cannot be used (no SPN match), NTLM must stay allowed
   from the host for the operator's account; **not tested:** a domain-only account without NTLM rights.
8. **guacd hardening (S-A4).** Works with `--cap-drop ALL`, `no-new-privileges`, read-only root, `--user guacd`, pids and
   memory limits, `ulimit core=0`, default seccomp, **plus `tmpfs /home/guacd`** (without it FreeRDP closes after the PDU:
   "Security negotiation failed"). A custom seccomp profile was not written. guacd 1.6.0 bundles **FreeRDP 2.11.7**.
   On an `internal` network the host reaches the container by its IP and the container reaches the bridge gateway
   address; a connection to the LAN or the internet fails.
9. **PowerShell Direct (S-A6).** As SYSTEM, with a credential built by `SecureString.AppendChar`: elevated (High
   integrity, can register a SYSTEM task) for a local admin that is **not** the built-in Administrator, with
   `LocalAccountTokenFilterPolicy` unset (the UAC remote restriction does not apply). Connect plus run: about 7 to 10 s
   steady state, 26 to 41 s for the first sign-in of an account (profile creation). A 90 s run in one session was fine.
   Wrong password: "The credential is invalid." Unknown VM id: `InvalidVMIdNotSingle`. **Error text cannot tell "guest not ready" from "unsupported"**:
   a rebooting guest, a Linux guest and a constrained-language guest (`__PSLockdownPolicy=4`) all give
   `PSSessionStateBroken` after 30 s. Classify by pre-checks (VM running, heartbeat OK, KVP `ProductType`/OS name
   says Windows), not by the message; retry once on the first session after a checkpoint restore (it failed once).
   A reboot took 113 s from `Restart-VM` to the first good session. A stopped or even **disabled** `vmicvmsession`
   did not block a session (it is started on demand), so "guest service missing" cannot be detected that way.
10. **Guest progress (S-A7), changes section 7.2.** Write progress as **values directly under**
    `HKLM:\SOFTWARE\Microsoft\Virtual Machine\Guest` (for example `EasyRMMInstall`), not under a subkey `...\Guest\EasyRMMInstall`
    (subkey values never reach the host). The host sees a write in about 0.5 to 0.7 s, an update in 0.5 s, a delete in 0.5 to 0.7 s,
    and a value written by a SYSTEM scheduled task in the guest about 9 s after the task starts. Limits: **value up to 1023
    characters** (2048 bytes; 1024 and above disappear), name up to at least 255 characters. The progress JSON must stay well under 1000 characters.
11. **Addresses (S-A12/S-A9), changes section 5.2.** On Windows 2025 the intrinsic KVP `NetworkAddressIPv4/IPv6` and
    `RDPAddressIPv4/6` hold a **deprecation sentence, not an address**; read `Msvm_GuestNetworkAdapterConfiguration`
    (`IPAddresses`, `Subnets`) or `Get-VMNetworkAdapter .IPAddresses` instead. Treat all of it as a suggestion. For a guest
    with the KVP service not in contact (Linux cloud image: status "No Contact") the **intrinsic items are junk numbers**
    (`OSDistributionName=128`, ...), so gate every KVP value on the "Key-Value Pair Exchange" status being `OK`.
    The neighbour table fills only after traffic: clear it, ping the subnet (29 addresses took 14 s one by one; ARP happens
    even when the guest drops ICMP) and read the entry **by the NIC's MAC**. Unanswered addresses show as `Unreachable` with a zero MAC: skip them.
    A **private switch** creates no `vEthernet` adapter and no neighbour entry: `no_host_path` can be decided from
    `SwitchType = Private` alone.
12. **Linux install (S-A8), changes section 7.3.** Pin the host key from an unauthenticated probe, verify before sending
    anything (a mismatch stopped the dial before the password callback ran). Send `<sudo password>\n<script or token>` on
    stdin to `sudo -S -p ''`; sudo reads exactly one line, so `bash -s` or `cat > file` gets the rest. A wrong password
    gives "Sorry, try again", missing password with `-n` gives "a password is required", both immediate. Write the token
    to `/run/easyrmm-install-<id>.tok` with `umask 077` (mode 600, owner root), start the unit with
    `systemd-run --unit easyrmm-install-<id> --property=RuntimeMaxSec=1800`; the unit kept running after the SSH
    connection closed and finished with `Result=success`. sudo logs the command line only (never stdin), so the sudo
    password and the token never reached the journal, `auth.log` or history. **Ubuntu's cloud image has no `hv_kvp_daemon`**
    (`hv_utils` is loaded, the userspace daemon is not installed), so Linux progress is "enrollment only" and the VM shows no IP in Hyper-V.
    curl, wget, systemd 255 and sudo 1.9.15 are present.
13. **`.rdp` file (S-A1).** The first bytes FreeRDP sends for `/vmconnect:<id>` and for a `.rdp` with `pcb:s:<id>` are
    byte-for-byte the same PDU (fixture). But FreeRDP's **import of the `.rdp` file did not complete a session**
    (closed before the screen), while `/vmconnect` did. So C6 cannot use the file with FreeRDP: prove the file with real
    `mstsc` (the owner step in 13.4 stays, and "Proven on" must say so), and prove the PDU and the console with `/vmconnect`.

## Proof guests left on HV1 (for P-A)

`hv-win-a` (Windows Server 2025 Standard Evaluation, Desktop Experience, Gen 2, 2 vCPU, 3 GB, 40 GB dynamic, `C:\HyperV\hv-win-a`,
10.77.0.11, local admins `hvtest` and `Administrator`, RDP with NLA from 10.77.0.1 only, PS remoting on, no agent) and
`hv-lin-a` (Ubuntu 24.04 cloud image, Gen 2, 1 vCPU, 1 GB, 10 GB, `C:\HyperV\hv-lin-a`, 10.77.0.12 by cloud-init, user `hvtest` with a
sudo password, SSH, no agent). Both have the checkpoint `clean` (standard, taken running) and are **Off**. The host vNIC on
`EasyRMM-Test-Internal` has `10.77.0.1/24`. The guest passwords are in the spike runner's private files, not in the repo.
The Windows image was applied with DISM (the setup ISO is attached to the host, not the guest); it took about 30 minutes on this
storage, because writing many small files to the mounted disk ran at about 2 to 3 MB/s.

Not done, and why:

- **Domain-joined guest** (S-A6): the guest has no route to a domain controller, and joining would create a computer object in the owner's test domain.
- **Windows 10/11 guest** (S-A6): no image on hand.
- **Guest with `vmicvmsession` missing** (S-A6): the service cannot be made unavailable by stopping or disabling it.
- **Enhanced-mode clipboard** (S-A3), a **custom seccomp profile** (S-A4), **server-side guacd session recording**.
- **NAT window**: not needed by any spike (no guest egress). The install proofs (P-A) still need it under the section 17 rules.
- Defender's file scanning slowed the image apply a lot; an exclusion was refused (a security setting, not mine to change), so none was added.

## Fixtures (S-A12), `testdata/spike/fixtures/`

- `cim.hv-win-a.running.kvp-ok.json`: Windows guest, running, every integration service OK. Holds `Msvm_GuestNetworkAdapterConfiguration`
  (static 10.77.0.11, `ProtocolIFType 4098`), the intrinsic KVP items (including the deprecated address keys), the one guest item
  (`SessionMonitor`), `Get-VMNetworkAdapter`, and the host neighbour table.
- `cim.hv-lin-a.running.no-kvp-daemon.json`: Linux guest, running, KVP "No Contact": empty guest configuration, junk intrinsic items,
  neighbour table with `Unreachable` zero-MAC rows and the guest's `Stale` entry.
- `host.2179.listener-and-firewall.txt`: the listener, the firewall rule, the certificate fingerprint and the pre-connection PDU bytes.
- `capture-cim.ps1`: the read-only script that produced the two JSON files (replace `__VM__`).

## Left on HV1 and the dev machine

HV1: only the two proof guests, their disks and cloud-init ISO under `C:\HyperV`, and the `10.77.0.1/24` address. Temporary things
removed and checked: the inbound rule scoped to the dev machine, the forwarders and their scheduled tasks, the dead-man task, the
two test accounts (Hyper-V Administrators is empty again), the enhanced-session setting (back to False), the staging folder
`C:\Windows\Temp\EasyRMM-hvspike-7c41e2`. The firewall state (307 rules, sha256 and profiles), the listening ports and the NAT count
are identical to the state recorded before the first change. The vSwitch `hvspike-priv` and the VM `hvspike-nonic` were removed.
Dev machine: containers `hvspike-guacd` and `hvspike-guacd-iso` and the network `hvspike-iso` removed; no `iptables`, `nft` or
`ufw` command was run (Docker made its own rules). The guacd image `guacamole/guacd:1.6.0` stays in the local image store.

## Decided in review

- NAT was not turned on at all: no spike needed guest egress (the install proofs in P-A do, under the section 17 rules).
- The Windows guest uses Desktop Experience (a console that shows something, and the larger of the two images).
- The relay stand-in listens on HV1 (restricted by firewall rule and by source address to the dev machine); the product's agent dials out. The
  protocol path after the first TCP connection is the same.
