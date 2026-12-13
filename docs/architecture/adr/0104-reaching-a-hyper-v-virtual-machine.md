# ADR-0104: Reaching a Hyper-V virtual machine

* Status: Accepted (2026-12-06, after an independent review of the plan and the owner's answers below). Built in
  rc.27: the console, remote desktop through the host, the sessions list and the guacd service. Built in rc.33: the
  one-click agent install in a Windows guest through PowerShell Direct (feature 3, WP-A6) and in a Linux guest over SSH from the host (WP-A7). Built in rc.34: the one-click console with a temporary host account (WP-A8, see the amendment of 2026-12-07). The contract is in
  `internal/hvaccess`. Tested with a real guacd and a stand-in RDP server, and the install with stand-ins of PowerShell
  Direct and the guest, and the Linux install with real Debian 12 and Rocky Linux 9 machines in containers; not yet proven end to end on a real Hyper-V host through the real agent (the install's wrong
  password check, PowerShell logging and the link confirmation included), nor with the `.rdp` file in the real `mstsc`.
* Asked for by the owner (2026-12-06), verbatim: *"I want the user to be able to direct RDP to any Hyper-V VM right from
  our GUI, but not using EasyRMM. We should find a way to direct connect to the console just like you do in hyperv
  manager, and we should find a way to proxy RDP sessions as an alternative. I also want a single click button that will
  install the easyrmm agent into any hyperv VM from our GUI."* Owner answers, same day: **Q-A1** guacd, in its own
  isolated internal network (no host networking, no published ports, reachable only by the EasyRMM server), chosen over
  IronRDP in the browser and over a `.rdp` file alone. **Q-A4** yes: the install proofs may use NAT under the guest-link
  test's rules (on only for the run, a dead-man timer removes it, the guest's firewall allows out only to the EasyRMM
  server, never bridged). **Q-A0** the reading below stands. Everything else here is *decided in review*.
* Builds on: ADR-0099 (§1b failure safety, §6, §7), ADR-0059 (the agent channel), ADR-0073 (winmod, native actions),
  ADR-0076 (risk tiers), ADR-0079 (saved RDP credentials, amended below), ADR-0081 (keystore, native executor),
  ADR-0007 (audit), ADR-0015 and ADR-0047 (deployment tokens), ADR-0026 (RDP sessions). Cites ADR-0095 section C.
* Amended 2026-12-12 (see the last amendment): the console's enhanced session, a centred basic session, and the host setting.
* Amended by ADR-0107: decision 5 is replaced; the relay gains a native front end (the Remote Desktop app through a
  gateway on the server) and a lifecycle per front end, and a third kind, `device_rdp`.
* Amends: ADR-0099 §6 ("VMConnect: later" becomes built, as the console below) and §11 ("local host only" gains one
  exception: the relay's connection to that host's own VM, and why it is not an open pivot). ADR-0079 (a new grant
  purpose; see its amendment of 2026-12-06).

## Context

How the owner's words are read (Q-A0): the **console** works without the EasyRMM agent in the VM and without a network
in the VM, and the operator can take a **`.rdp` file** to open in their own `mstsc`. "Any VM" for the install is bounded
by one fact, stated everywhere the feature appears: **the VM needs a network path to the EasyRMM server**.

What exists, read at `origin/main` and `int/hyperv` on 2026-12-06:

* Remote sessions today are MeshCentral's, per device, in an iframe. There is no local tunnel, no `.rdp` download and no
  guacd. ADR-0022 refuses every routing instruction (`tcpport`, `tcpaddr`, `udpport`, `udpaddr`); ADR-0026's gateway
  admits `mstscrelay.ashx` only for a node ID with an RDP grant.
* **MeshCentral cannot do the console.** Read on 1.3.1 and on the 1.3.2 that `deploy/docker-compose.yml` pins (same
  result): its relay targets `node.rdpport`, else 3389, on the device itself (`apprelays.js:1015,1022`; `:1016,1023` in
  1.3.2), one value per node. Its RDP client requests `PROTOCOL_SSL | PROTOCOL_HYBRID` (`rdp/protocol/x224.js:144`)
  and no file of the client mentions `preconn`, `pcb` or `2179`, so it cannot send the pre-connection PDU that carries
  the VM's ID. Setting `node.rdpport` to 2179 would be per host, not per VM, and would break the host's own RDP. A
  loopback shim in the EasyRMM agent would be the agent's first listener and would fail the same per-node way. Its
  agentless relay device groups would store an address that nothing re-checks, and EasyRMM refuses them.
* **ADR-0095 section C rejected guacd for Quick Assist** ("a fine dependency licence-wise", but RDP to a temporary
  account on a user's PC is not the user's session) and said ADR-0026's gateway "remains the right tool for installed
  devices". What changed: this is RDP to **a Hyper-V host's own VM console service, or to one of its own VM's
  addresses, over the host agent's relay**, which MeshCentral's path cannot do, and no user's PC or session is involved.

## Decision

A Hyper-V host's agent relays **one TCP stream** to the host's own VM console service (`127.0.0.1:2179`), or to **one
of a VM's own L2-verified addresses**; the server drives `guacd` (isolated network) to speak RDP over it; the browser
shows it with `guacamole-common-js`. Agent install uses PowerShell Direct (Windows guests) or SSH from the host (Linux
guests), as a §1b operation of ADR-0099.

1. **One new component: `guacd`** (Apache-2.0, FreeRDP inside), in its own `internal: true` bridge network with no
   egress, with `no-new-privileges`, `cap_drop: ALL`, a read-only root, a non-root user, `pids_limit`, a memory limit,
   `ulimits core: 0` and Docker's default seccomp profile (a custom, narrower profile is not built). Why: it speaks CredSSP and the pre-connection blob today, the typed
   credentials never reach the browser (the server performs the handshake), and one viewer serves both features. The risk
   is real and is the owner's Q-A1: FreeRDP parses replies of guest-controlled RDP servers and has regular memory-safety
   fixes. The isolated network is what contains it. Rejected: IronRDP WASM (no C parser, but the typed credentials sit in
   the page), `grdp` (unmaintained).
2. **One relay, two target kinds.** `console`: always `127.0.0.1:2179`. `guest_rdp`: one address of the VM proven by the
   host, and one port. The agent dials **out** to the server; **nothing listens** on the host; **no firewall port or rule
   is created**. No name resolution anywhere in the relay.
3. **A target is proven from Hyper-V's own configuration and the host's own layer-2 view, never from what the guest
   writes.** The destination must have a neighbour entry on an interface of the VM's own switch whose MAC equals a MAC of
   that VM's adapters. Guest-reported addresses and ports only *suggest* what to try. After `connect()` and before the
   first byte is copied the entry is read again. Loopback, link-local (except on the VM's switch), multicast, the host's
   own addresses, the server's address, IPv4-mapped, NAT64 and 6to4 forms are denied; the literal address is dialled; a
   test fails the build if a resolver appears in the relay or SSH packages. Ports: 3389, or one the operator typed with a
   typed confirm; never 2179 for a guest. A host with no interface on the VM's switch (a private switch) says
   `no_host_path` at once. An honest limit: a fully compromised server can already run SYSTEM jobs on every host; these
   checks protect against a bug, a stolen browser session, a wrong target and a hostile guest.
4. **Credentials.** Console: a **host** account in Hyper-V Administrators, typed per session, or a saved credential
   **marked "allowed for VM console"** (opt-in per credential). Guest RDP: a guest account, typed, or a saved credential
   of the linked guest device. A Hyper-V session creates a remote grant of kind `hyperv_console` or `hyperv_guest_rdp`, so
   `rdpcreds.OpenForSession`'s checks (dev scope, step-up within 5 minutes, audit) stay as they are; ADR-0079 is
   amended. Typed credentials live in memory only, in a `Secret` type (bytes, `String()` is `***`, zeroed), at most 20
   seconds. The relay never authenticates to 2179 with the agent's SYSTEM identity.
5. **Direct option:** a `.rdp` file (`full address`, `server port:i:2179`, `pcb:s:<VMID>`, `negotiate security layer:i:0`, no password) for the operator's
   own `mstsc`. It works **only where the network already allows port 2179 from the operator**; the dialog says so.
   EasyRMM opens nothing. A scoped, expiring firewall rule through the Firewall module is later and not built.
   **Replaced by ADR-0107 (2026-12-08):** the file now names a gateway on the EasyRMM server's port 443 and carries a
   single-use token, so it works off-net; the direct file to the host's LAN address is removed.
6. **Permissions.** The console and guest RDP need `device.remote_desktop` at the host's site **and on the linked guest
   device**, and the console needs the new permission **`hyperv.console`: Site Administrator and Organization
   Administrator yes, Technician no**, because a Hyper-V Administrators account reaches every VM on the host. Step-up on
   every open and install. Anything the caller may not see, including another organization's host or VM or a linked
   guest device without the right, is 404, never 403.
7. **Agent install** is a §1b operation on the host runner, journaled **before** the guest session opens. In the guest one
   idempotent function whose steps are ordered so a cut at any point leaves nothing live: folder with a restricted ACL,
   the self-removing cleanup task first, `run.ps1`, the install task, the token file **last**, then start. The token
   reaches the installer through the environment, never a parameter, and no secret is ever a literal in PowerShell.
   Linking after install is "install_token, unconfirmed" until the enrolling device's serial or MAC set matches the VM's;
   a contradiction is `enrolled_unverified`, shown as a proposal. One open install per `(organization, VM)`.
8. **Failure safety.** The relay and viewer change no Hyper-V state. Open sessions and installs block the VM's
   `turn_off`, `reset`, `delete`, `checkpoint_apply` and move through the blockers, and `vm_busy` refuses starting a
   session or an install while the VM has an open operation (both directions). Every close has a recorded reason; the
   server's ping and a reaper end sessions whose agent vanished, and every open row becomes `closed (server_restarted)`
   on start.
9. **Stated up front, in the menu, the dialog and this ADR:** the install needs a network path from the VM to the
   EasyRMM server, and there is no offline mode. Out of reach by design: Windows 7 and Server 2012, Linux without
   systemd, ARM, nested guests, Linux guests with no address the host reaches, and guests on a private switch.
10. **No session recording in v1.** Guest RDP clipboard is off by default, an organization setting. The console has no
    drive, printing, audio, wallpaper or SFTP, ever. Pairing of the browser and agent streams is in one server process
    (like Quick Assist Direct), so one server instance is assumed.
11. **Feature 2's value is stated honestly.** Guest RDP matters for guests that are **not devices** and have an address
    the host can reach; a linked guest with an agent keeps its normal RDP button. It is built after the console, and is
    the only part with pivot risk. WP-V's keystroke console of ADR-0099 stays until the console is proven.

The shared contract (frames, close codes, job parameters, table shapes, refusal codes, the pre-connection parser's accepted
forms, the accepted VM states) is `internal/hvaccess/contract.json`, which `gen.sh` turns into the Go and TypeScript copies.
The operator's page is [Hyper-V access](../../operations/hyperv-access.md).

## Alternatives rejected

* **MeshCentral's relay with a changed port or an agentless relay group:** cannot send the PDU, is per node, and
  stores an unchecked address (Context).
* **A loopback listener in the EasyRMM agent:** the agent's first listener, with the same per-node race.
* **IronRDP in the browser:** typed credentials in the page; kept as the owner's alternative.
* **A local tunnel for the operator's own client:** needs a program on their computer. Not built.
* **Copying the installer into the guest instead of downloading it:** the installer downloads the agent anyway, so a copy
  does not remove the need for a route; one fewer moving part keeps the documented install path (ADR-0008).

## Consequences

* A third-party C component, `guacd`, joins the compose file and `THIRD_PARTY_NOTICES.md`; so does
  `guacamole-common-js` in the console bundle.
* The agent gains its first outbound relay (`agent/hvrelay`) and an SSH client (`agent/hvssh`); agent releases carry them.
  Older agents answer `agent_too_old`.
* The audit grows by rows for each open and close, and denied attempts.
* **Accepted risk (R-A5):** guacd's port 4822 can be reached by any process on the server's host, not only by EasyRMM,
  because the published address is a loopback or bridge address of the host. What guacd holds at any moment is one
  session's credentials, and the server's gateway listener that guacd dials exists only while a ticketed session is open.
  The isolated network contains guacd's own egress, not who can talk to it.
* The proofs need a short NAT window on the test host's internal network, under the owner's Q-A4 rules.

## Amendment (2026-12-07): the console signs in with a temporary account

* **Why:** the owner asked why a console, which only shows the VM's own screen, needs a host user and password typed. VMMS
  checks the connecting account against the host's accounts, so something must be given; it need not be typed.
* **What:** by default one click opens the console. The host's agent (SYSTEM) makes a local user `EasyRMM-C-<8 hex>` with a
  random password of 40 characters from the operating system's random source, no administrator or Hyper-V Administrators
  membership, a password that never expires and cannot be changed, and an account expiry. It then runs
  `Grant-VMConnectAccess -VMId <the VM> -UserName <host>\<user>`: console rights to that one VM only
  ([the cmdlet](https://learn.microsoft.com/powershell/module/hyper-v/grant-vmconnectaccess)). The user's description holds
  its expiry: `EasyRMM console <8 hex> exp <UTC time>`.
* **Where the password goes:** the agent sends the name and password to the server in one control frame (`account`) on its
  own TLS relay stream, before `ready`, and zeroes its copy. The server holds them in memory until guacd's handshake and
  zeroes them. They are not in a job, a result, a snapshot, a journal line, an audit row, a log line or an error. (The brief's
  first idea was the job's result; results are stored with the job, so the stream is used instead.) The script that makes the
  account reads the password from standard input and builds a `SecureString` one character at a time, so no cmdlet parameter
  holds it and PowerShell module logging does not record it.
* **Removal:** every way a relay ends (the viewer leaves, the operator ends it, idle, hard end, takeover, `device_moved`, the
  server stopping or restarting, the agent's stream closing) ends the agent's relay, which revokes the grant and deletes the
  user, once. **Dead-man:** the agent removes every `EasyRMM-C-*` account when it starts (no relay survives an agent) and every
  five minutes removes those past their expiry (the session's longest life plus ten minutes), never one of a running relay; the
  account itself also expires in Windows at that time.
* **Fallback:** when a temporary account cannot work, the dialog shows today's account form with one sentence saying why. The
  console's facts say it for a domain controller (no local accounts) and for a Hyper-V module without the grant cmdlets; the agent
  says it, before it makes anything, for a policy that denies network sign-in to local accounts (the effective "Deny access to
  this computer from the network" holds Local account, Everyone, Users or Authenticated Users) and when Windows refuses to make
  the account; an older agent answers `agent_too_old`. "Use another account" stays as a link for typed or saved accounts.
* **Unchanged:** the `hyperv.console` permission (a Technician has none), step-up on open, one console per VM with takeover,
  an audit row per session (the close row also names the account made, never a password), and remote desktop through the
  host, which signs in to the guest and still needs the guest's own account.
* **ADR-0095 §C:** Quick Assist rejected a temporary account on a user's PC because it would give a different session from the
  user's. Here the account opens VMMS's console of a VM, the same screen any Hyper-V administrator sees, and no user session is
  involved. The review's concern about a saved host credential being a master key is smaller too: this grant is one VM for one
  session, and nothing is saved.
* **Logs:** the account's creation (4720, made by the SYSTEM logon, with the agent's name shape) does not raise the "Account
  created" detection. Adding it to Users (4732) was never a privileged-group alert.
* **Proven on:** the account script on stand-ins in both PowerShells, and for real on the CI runner (a real VM, the real grant,
  a real network sign-in with the made password, removal and the sweep). Not yet on the test host through the real agent and
  guacd: see `docs/notes/feat-hyperv-console-oneclick.md` for what that proof must show.

## Amendment (2026-12-12): the console fills the window (enhanced session, centred basic session)

The owner's report on rc.39: the console of hv-win-a showed the login screen with "a big black area to the right of the RDP area,
not filling the view dynamically". Cause, measured on the test host (Windows Server 2025) with guacd 1.6.0, the pinned image,
against the VM's console:

* The console was always a **basic** session (`security=vmconnect`, the bare VM ID). Its display is the VM's own video, 1024 by
  768 whatever size the session asks for, and guacd's `resize-method=display-update` does not change it (three runs, with the
  resize asked 8 to 55 seconds after the first frame: no size change).
* The viewer then scaled that 4:3 display to fit with its shape kept, and left it at the left of the window: in a wide window the
  rest was black. Not a fault of guacd or the relay.

What is decided:

1. **Enhanced session where the host offers it.** With the host's `EnableEnhancedSessionMode` on, the console's preconnection
   string is the VM ID plus the contract's one suffix (`;EnhancedMode=1`), the form `vmconnect.exe` uses. Measured: the session
   then starts at the size the viewer asked for (1600 by 900 came back as 1600 by 900) and the sign-in happens in the guest. The
   server decides from the host's own `console_info` (`enhancedMode`), read within two minutes (the viewer reads it just before it
   opens); with no fresh read the console is basic. The agent now accepts the suffix (`EnhancedBuilt`, until now never set), and
   the contract is unchanged: exactly that one suffix, nothing else.
2. **Dynamic resize is not available, and the page does not pretend it is.** guacd's `display-update` did not resize the enhanced
   session either (measured). Its `resize-method=reconnect` did (1280 by 720, then 1600 by 900, 6 to 8 seconds each), but it
   opens a new RDP connection, and the relay accepts exactly one connection from guacd per session (this ADR's bridge rule), so
   it is not used. A console session therefore has the size the viewer's window had when it opened, and later window changes
   scale it. The console sends no size requests (a remote desktop session still does, and its `display-update` works).
3. **The basic session is centred**, shown at the best fit with its shape kept, in the middle of the window (not at the left).
   Its size is the VM's video; `Set-VMVideo` could raise it but changes the VM's configuration, and EasyRMM does not change a VM
   for a display.
4. **Fallback.** A console that asked for the enhanced session and ended before its first frame (the guest has no Remote Desktop
   Services, an older agent without the suffix, the guest refused) opens the basic session once, with no click (`basic: true` in
   the open request), and says so in its header. The header always says which session it is.
5. **The host setting is the operator's, never silent.** `hyperv.host_enhanced_session` (Hyper-V module, `hyperv.manage`, tier
   2: the computer's name typed) turns the host's enhanced session mode on or off from the host's Overview; it is audited like
   every winmod change, is off unless turned on, and nothing else turns it on. The credentials model of ADR-0108 is unchanged:
   the account chosen for the console is still the host account; the enhanced session adds the sign-in inside the guest, which
   the person does in the window (the guest does not know the host's temporary account).

## Proven on

Nothing yet. The module's rule applies: Windows Server 2025 only. The `.rdp` file will be proven with FreeRDP first;
until a person opens it in real `mstsc` and the step is recorded, "proven" says FreeRDP only.
