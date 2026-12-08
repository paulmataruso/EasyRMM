# Opening a remote desktop in the Remote Desktop app

Status: planned (ADR-0107, proposed). Nothing here is built yet; this page is what operators and administrators will need,
written now so the build matches it.

You download a `.rdp` file from the console, open it, and Windows' own Remote Desktop app connects to **the EasyRMM
server on port 443**. The server passes the connection through the computer's agent. The target does not need to be on your
network, and you need no VPN and no open port on the target.

It opens: a Hyper-V virtual machine's **console**, a virtual machine's **remote desktop through its host**, or an
installed Windows **computer's own remote desktop**. Choose *Remote Desktop*, then *In the Remote Desktop app*.

## What you need

* Windows with the Remote Desktop Connection app (`mstsc`). The Mac app is not supported for the console and is untested
  for the others.
* The EasyRMM server reached by a **name**, with a certificate your computer trusts. A server reached only by IP address
  cannot use this; the button says why.
* A server on an **internal certificate authority** needs that authority trusted on your computer. A public name with
  Let's Encrypt avoids this; the dialog offers to add one.
* For a computer: Remote Desktop is turned on there and its agent is online and up to date.

## Using it

1. Open the file within **2 minutes**. It works once. If it fails, or you close the session, download a new one.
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

## When it fails

Windows shows one message for every refusal by the gateway: **"There was a problem connecting to the remote resource"**,
error code `0x3000008`. The reason is in the console: open the computer's *Remote Desktop* dialog and look at its sessions
list, or the audit log (`rdgw.tunnel_denied`).

| Reason shown | What to do |
|---|---|
| The file was already used / was opened too late | Download a new file. |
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

**Reverse proxies and TLS offload.** If a proxy terminates TLS in front of EasyRMM it must:

* pass the method `RDG_OUT_DATA` with `Connection: Upgrade` and `Upgrade: websocket` for the path `/remoteDesktopGateway/`;
* not cut a quiet connection sooner than **three minutes** (the app sends a keepalive once a minute). nginx's default
  `proxy_read_timeout` of 60 seconds is too short.

If the upgrade is refused the app falls back to a transport EasyRMM does not serve, and the operator sees `0x3000008`.

**Firewall.** No new port: the traffic is on 443. Nothing opens on the server, the host or the computer. The agent connects
**from the computer to itself** (127.0.0.1) for an installed computer's own remote desktop. That has two effects:

* Windows logs the logon as coming from localhost. Detections such as the Sigma rule "RDP Login from Localhost" will fire.
  The same is true of the browser remote desktop through MeshAgent.
* The computer's *inbound* Remote Desktop firewall scope, including EasyRMM's own firewall policies, does not apply to
  this path. Use the permission `device.remote_desktop` and the organization switch to control who may use it.

**Copies of the file.** The token in the file is good once and for 2 minutes. A copy found later in Downloads, a synced
folder or a sample sent by Defender is useless.

**Not supported yet.** Reconnecting to the same session through the same file; Kerberos through the gateway (domains that
restrict NTLM fail, as they do in the browser); trusting the publisher by Group Policy (the signing certificate changes at
each renewal).
