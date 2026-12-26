# Opening a remote desktop in the Remote Desktop app

Status: the server side is built (ADR-0107): the gateway, the file and its signature. It has been proven in tests and in a
spike with a real `mstsc`; the proofs on real computers and virtual machines are still to do, and what each one found is in
the ADR.

You download a `.rdp` file from the console, open it, and Windows' own Remote Desktop app connects to **the EasyRMM
server on port 443**. The server passes the connection through the computer's agent. The target does not need to be on your
network, and you need no VPN and no open port on the target.

It opens: a Hyper-V virtual machine's **console**, a virtual machine's **remote desktop through its host**, or an
installed Windows **computer's own remote desktop**. Choose *Remote Desktop*, then *In the Remote Desktop app*.

## In the console

There is **one** entry, **Remote Desktop**, in the same places for every Windows computer: the device page's header, the
quick connect panel beside a device in a list or tree, and the dashboard. One click opens the session in a window of its own;
on the device page the arrow beside it holds **Open in a new window**, **Open in a new tab**, **Open in this tab** and
**Open in Remote Desktop app** (the quick connect panel has icons for this tab and the app). A
virtual machine has the same two ways in its menu: **Console** and **Remote desktop** open a window at once, and **Console in
the Remote Desktop app** and **Remote desktop in the Remote Desktop app** make the file. The app is for Windows computers
only.

| Way | Where it opens | What the app asks for |
|---|---|---|
| **Remote Desktop** (the main click) / **Console**, **Remote desktop** (virtual machine) | A window of this console | Which saved account to use, when one applies (see [Choosing the account](hyperv-credentials.md#choosing-the-account)); a console only when more than one applies. |
| **Open in Remote Desktop app** | Your own Windows Remote Desktop app | A computer: the computer's Windows sign-in (saved credentials work only in the browser). A guest: the virtual machine's Windows sign-in. A console: no Windows sign-in, the account is in the file and the one-time password is shown in the dialog. A console that falls back to a host account: an account of the Hyper-V host. |

When the app cannot open, its dialog says why in a plain sentence (the agent is too old, the computer is offline, the gateway
or the organization's setting is off, the server has no trusted web name yet). The entry itself is disabled only when neither
the window nor the app can open. A person who may not open a remote desktop on the computer does not see the entry; a Technician
does not get a console (`hyperv.console`) but does get the guest and computer choices. The download asks for the second
factor (step-up) when it has not been confirmed lately; if you give up, the dialog says to confirm and try again.

The dialog makes the file as soon as it opens, and after the download it shows:

* the name Windows asks you to confirm (`dc01-3fa2c1d0`);
* "Use the file within 2 minutes", and that the app can reconnect with the same file if the connection drops;
* the latest time the session can last;
* for a console with a temporary account, the **one-time password** panel: masked, with **Show** and **Copy**. It is shown
  once, kept only in that dialog (never in the browser's storage or cache) and gone when you close the dialog or leave the
  page. Sixty seconds after **Copy** the page empties the clipboard if it can read that it still holds the password; if the
  browser refuses the read it does nothing. The panel says the account can also make network logons to the host until the
  session ends, and asks you not to tick "Remember me".
* the line about the certificate: your computer must trust this server's certificate; a public name with Let's Encrypt
  avoids that.

A computer's dialog also lists its sessions in the Remote Desktop app, with **End** for the person who opened one and for
anyone who may configure the computer. Each session in the app shows the address it connected from, and says so when that
is not the address the file was downloaded from. A host's **Tasks** list shows the same sessions of its virtual machines, marked
"Remote Desktop app", with End as before. Browser sessions through MeshCentral have no live list yet.

The older ways to reach a console from your own network (the `.rdp` file with the host's address, the port 2179 panel and the
address chooser) are gone: almost every agent is off-net, so the file now always goes through the server.

## What you need

* Windows with the Remote Desktop Connection app (`mstsc`). The Mac app is not supported for the console and is untested
  for the others.
* The EasyRMM server reached by a **name**, with a certificate your computer trusts. A server reached only by IP address
  cannot use this; the button says why.
* A server whose only certificate is from **its own internal authority** cannot use this either: the button says there is
  no trusted name. A public name with Let's Encrypt (or your own certificate, or a proxy's) fixes it, and the dialog offers
  to add one.
* For a computer: Remote Desktop is turned on there and its agent is online and up to date.

## Using it

1. Open the file within **2 minutes**. If it fails, or you close the session, download a new one. If the **connection
   drops**, the app reconnects by itself, or you can open the same file again: see [Reconnecting](#reconnecting).
2. Windows shows its own warnings:
   * **Once per Windows user:** "You are opening an RDP file which will establish a connection to another computer."
     Tick the box and choose OK.
   * **Every time:** "Verify the publisher of this remote connection". The publisher is this server's name. The list of
     things the remote computer may use (clipboard, printers, smart cards, passkeys) starts **unticked**; tick only what you
     need. Choose Connect.
3. Type the target's account when Windows asks. Computers and guest remote desktops use an account of that computer. A
   **console** opened with a temporary host account shows the account name in the file and the password **once** in the
   console dialog (Show, Copy). Do not tick "Remember me" for it. Copy puts the password in Windows clipboard history, and in
   cloud clipboard sync where that is on.
4. The remote computer is named like `dc01-3fa2c1d0`: its name and the first 8 characters of its ID. Windows shows that as
   the name to check. It is not the computer's real name, on purpose.

## Reconnecting

A file opens one connection at a time. When that connection is lost (a network change, sleep, a proxy cutting it), the same
file connects again if all of this holds:

* the connection was lost less than **3 minutes** ago;
* nobody ended it on purpose: you did not close the session or sign out in it, nobody pressed **End**, and your sign-in and
  rights are as before (they and the computer are checked again each time);
* the file has reconnected fewer than **10** times, and the first connection is within the longest time a session can last.

Each reconnect is a new line in the sessions list and an audit row (`rdgw.tunnel_reconnect`). A console opened with a
**temporary account** cannot reconnect, because the account is deleted when the session ends: download a new file. A server
restart or upgrade also ends this: download a new file.

## When it fails

Windows shows one message for every refusal by the gateway: **"There was a problem connecting to the remote resource"**,
error code `0x3000008`. The reason is in the console: open the computer's *Remote Desktop* dialog and look at its sessions
list, or the audit log (`rdgw.tunnel_denied`).

| Reason shown | What to do |
|---|---|
| The file was already used / was opened too late | Download a new file. This includes opening it while its session is still connected, or after the reconnect limits above. |
| Your sign-in ended / account turned off | Sign in again. |
| Your access to this computer was removed | Ask an administrator. |
| Opened from a different address | Your organization requires the same address for the download and the app. Turn off *same address* in the organization's Remote Desktop settings or open the file from the same computer. |
| The computer's agent is too old | Update the agent. |
| Remote Desktop is turned off on this computer | Turn it on there. |

A session also ends when your sign-in is revoked, your rights are removed (checked every 5 minutes), the feature is turned
off, or the computer moves to another organization.

## For administrators

**Settings.** Organization: opening in the Remote Desktop app (on), requiring the same address (off), showing the console's
one-time password (on), and the clipboard. Platform: the gateway switch (on; the endpoint is reachable only while a file
is waiting to be used) and the file's lifetime (120 seconds; 30 to 600).

**The gateway's name.** There is no extra DNS name and no second certificate. The gateway answers on the server's primary
web name, the one the console uses, at `/remoteDesktopGateway/`, and the file names that same name. When the primary name
moves (a name change in the console), the gateway and new files move with it; a file made before the move names the old
name, which no longer serves the gateway, so download a new one. On a server whose web name is on a port other than 443, the
file carries the port.

**Why one name works.** `mstsc`'s gateway connection offers no HTTP/2 and gets HTTP/1.1, which the tunnel needs. For
domain-style logons `mstsc` also opens a second connection to the same name for `/KdcProxy` (Kerberos through a gateway)
and offers HTTP/2 on it. EasyRMM answers `/KdcProxy`, and the RPC-over-HTTP paths `mstsc` falls back to, with an empty
`404` at once; `mstsc` ignores it and signs in with NTLM. Nothing else on that name changes.

**The file's signature.** Every file is signed when the server can: with the certificate and key the server shows on the
gateway's name at that moment (its Let's Encrypt or own certificate, ECDSA P-256 or RSA 2048 and up), so a renewal needs no
step. Windows then shows "Verify the publisher of this remote connection" with the server's name as the publisher, instead
of "Unknown remote connection". The signature covers the target, the port, the pre-connection string, the security layer
and the gateway's names; the token and the account are outside it. The files use `authentication level:i:0`, because the
target name is a label no certificate can match. That does not weaken the check of the **gateway's** certificate.
A file is left **unsigned** (and still works, with the orange warning) when TLS ends at a proxy (the server holds no
key), the key is of another kind, or no certificate is ready. Trusting the publisher by Group Policy is not supported: the
signing certificate changes at each renewal. Whether Windows accepts a certificate that lacks the code-signing purpose (as
Let's Encrypt's) as a publisher is not proven yet.

**Reverse proxies and TLS offload.** If a proxy terminates TLS in front of EasyRMM it must:

* pass the method `RDG_OUT_DATA` with `Connection: Upgrade` and `Upgrade: websocket` for the path `/remoteDesktopGateway/`;
* not cut a quiet connection sooner than **three minutes** (the app sends a keepalive once a minute). nginx's default
  `proxy_read_timeout` of 60 seconds is too short.

If the upgrade is refused the app falls back to a transport EasyRMM does not serve, and the operator sees `0x3000008`.
With TLS ended at a proxy the server holds no key, so the files are unsigned.

**Abuse limits.** The endpoint is armed only while a file waits to be used or can still reconnect (its session is
connected, or was lost a few minutes ago); otherwise it is a plain `404`. Each address (or
IPv6 /64) may have 4 connections at once and 20 a minute before it signs in, the server 200 at once (more are refused with
`503`, and a platform notice is raised when that happens three times in ten minutes), and a connection must redeem its token
within 10 seconds. Ten failed redemptions lock an address out for ten minutes (audit `rdgw.lockout`), unless it opened a
session in the last hour. Unknown tokens are one audit row per address per ten minutes (`rdgw.unknown_token`).

**Firewall.** No new port: the traffic is on 443. Nothing opens on the server, the host or the computer. The agent connects
**from the computer to itself** (127.0.0.1) for an installed computer's own remote desktop. That has two effects:

* Windows logs the logon as coming from localhost. Detections such as the Sigma rule "RDP Login from Localhost" will fire.
  The same is true of the browser remote desktop through MeshAgent.
* The computer's *inbound* Remote Desktop firewall scope, including EasyRMM's own firewall policies, does not apply to
  this path. Use the permission `device.remote_desktop` and the organization switch to control who may use it.

**Copies of the file.** The token in the file must be used within 2 minutes, for one connection at a time. After that it
only reconnects a lost session, within 3 minutes of the loss. A copy found later in Downloads, a synced folder or a sample
sent by Defender is useless once the session has ended on purpose or the time has passed.

**Not supported yet.** Kerberos through the gateway (domains that
restrict NTLM fail, as they do in the browser); trusting the publisher by Group Policy (the signing certificate changes at
each renewal).
