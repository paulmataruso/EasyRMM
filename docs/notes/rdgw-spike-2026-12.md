# G1a spike: Remote Desktop Gateway, 2026-12-08

Stock rdpgw, FreeRDP 3 and real mstsc. No product code. All three gates are decided, and no owner step is needed.

| Gate | Verdict | One line |
|---|---|---|
| **T** token (PAA) mode | **GO** | mstsc sends the token as the PAA cookie, no gateway credential prompt, session opens (M-1, M-2, M-3) |
| **B** blob to 2179 | **GO** | F-2 (FreeRDP) and M-3, M-5e, M-3h1 (mstsc) show the VM's own lock screen through the gateway |
| **H** HTTP/2 | **GO** (one name), with one caveat | the gateway connection offers no ALPN at all; only a side connection to `/KdcProxy` offers `h2` |

Three findings change the plan (details below):
1. **mstsc presents the same token again on a second tunnel** when the target-certificate prompt appears. D-G6 (single use) only works with `authentication level:i:0`, which D-G17 already sets.
2. **A signed file with `pcb` outside the signed scope is refused** ("This RDP File is corrupted"). PCB must be in `signscope`.
3. **Every gateway failure shows one generic mstsc error (0x3000008)**, so the product must explain refusals in its own UI and audit.

## Environment and versions
| Item | Value |
|---|---|
| Dev host | 172.16.0.45; Docker; FreeRDP 3.33.1 under Xvfb; Go 1.27.3 |
| rdpgw | `468f70cf7524daccb17438b6dd3041f777e6aea5` (2026-11-07), built in Docker from source, header authentication |
| .74 (EASYRMM-W11) | Windows 11 Enterprise Evaluation, DisplayVersion 26H2, CurrentBuild 26300, UBR 9974; `mstsc.exe` file version 10.0.26100.8875; mstsc reports `RDG-Client-AppBuild: Type=OOB; Build=WinBuild Jan 01 2016 10.0.26100.9974;`. Hotfixes KB5127694 (2026-12-05), KB5132688, KB5132061, KB5121794 (2026-12-04). Newer than the April 2026 update, so the preflight passed. |
| .74 RDP before | off (`fDenyTSConnections=1`, the three "Remote Desktop" firewall rules disabled) |
| HV1 (.85) | hv-win-a, ID `8cbfa836-9d48-45a7-a280-dac6cfffcba2`; **Off at preflight**. Hyper-V Administrators was empty. HV1's own 3389 is off (`fDenyTSConnections=1`). |
| Token minting | rdpgw's own `/connect` flow with `Authentication: header` (trusted proxy 127.0.0.0/8), not OIDC. Token is a JWE, 228 to 230 characters, lifetime 5 minutes. |
| Test CA | EC P-256 root with a name constraint (permitted `DNS:rdgw-spike.test`). Leafs for `gw.rdgw-spike.test`: EC and RSA 2048 (serverAuth), EC and RSA 2048 (codeSigning), plus an untrusted second root with an EC leaf. |
| Logger | throwaway Go TLS terminator on 172.16.0.45:443 (443 was free). It logs each ClientHello (SNI, ALPN, versions, ciphers, signature schemes, raw extension list), the ALPN chosen, and every byte after TLS in both directions with timestamps, then forwards to rdpgw on loopback. Modes `h2` (ALPN `h2,http/1.1`, answers an h2 request with 421) and `h1` (`http/1.1`), a `-refusews` mode, and a cut on SIGUSR1. |

### Deviations from the brief (each one noted so you can judge it)
* **HV1's 3389 was off,** and turning it on is not in the removal table. So the "3389" runs used stand-ins: F-1 went to `.74:3389` (FreeRDP), and the mstsc 3389-type runs went to an **xrdp container** on the dev host (`127.0.0.1:33389`, label `xrdp-spike01`). Windows 11 allows one interactive RDP session, so nesting mstsc onto .74 itself would have kicked the session that drives mstsc. Gate T does not depend on the target type. **mstsc to HV1's own 3389 or an installed device is not proven.**
* **The test VM was Off.** I started `hv-win-a` for F-2 and the mstsc console runs, then did `Stop-VM -TurnOff` and `Restore-VMSnapshot clean`, as the P-A proof did. It is Off again.
* **Driving mstsc:** a PowerShell UI Automation script was not needed. FreeRDP held an interactive session on .74 as the test account; scheduled tasks `/it` started `mstsc.exe <file>` in that session; I clicked the dialogs with `xdotool` on the Xvfb display through FreeRDP. It was clean and repeatable.
* The RSA gateway leaf and RSA signing leaf were made but **mstsc was only run with the EC gateway leaf**. Signing was tested with both an RSA and an ECDSA signer.

## Runs
| Run | What | Result |
|---|---|---|
| F-1 | FreeRDP, `type:http`, access token, to .74:3389 (stand-in for HV1) | **PASS.** Desktop of the test account drawn (`out/F-1.png`). WebSocket, `RDG-Auth-Scheme: PAA`. |
| F-2 | FreeRDP `/vmconnect:<VM ID>` through the gateway to HV1:2179, local Hyper-V Administrators account (`/d:EASYRMM-HV /sec:nla`) | **PASS.** The VM's lock screen (`out/F-2.png`). Same with no gateway (`F-2d`). Without `/d:` and `/sec:nla` it times out with or without the gateway, so that is a client-argument matter, not the gateway. |
| F-3 | FreeRDP `no-websockets` | **Fails with stock rdpgw**: `RDG_IN_DATA` gets 401 (header auth has no identity on the IN channel). Setup limit, not an mstsc fact. Not used. |
| M-1 | mstsc, file with `gatewayhostname`, usage 1, profile 1, `gatewaycredentialssource:i:5`, `gatewayaccesstoken`, target `xrdp-spike01:33389` | **Gate T: PASS.** WebSocket upgrade, tunnel, channel, desktop of the xrdp target. No gateway credential prompt. |
| M-2 | M-1 with the logger in `h2,http/1.1` mode | **Gate H.** ALPN offered on the gateway connection: none. Connects. See below for the side connection. |
| M-3 | console file: `server port:i:2179`, `pcb:s:<VM ID>`, `negotiate security layer:i:0`, `full address:s:hv1-spike01`, target account stored with `cmdkey` | **Gate B: PASS.** The VM's lock screen (`out/M-3-console.png`). |
| M-4 | M-1 at level 2, level 0, and level 0 with the untrusted gateway certificate | see below |
| M-5 | signed files, RSA and ECDSA signers (signed on the dev host with `nfedera/rdpsign`'s method; Devolutions `psign` not needed) | see below |
| M-6 | behaviour | see below |
| M-7 | logger answers the WebSocket upgrade with 400 | mstsc falls back to RPC over HTTP (below) |

## Gate T: GO
mstsc, in token mode, sends `RDG-Auth-Scheme: PAA` on the upgrade request and puts the token in the tunnel packet. There is no `Authorization` header. The user is never asked for a gateway credential. The credential prompt that shows is for the target only (and `cmdkey TERMSRV/<label>` removes it).

* **HANDSHAKE_REQ:** major 1, minor 0, client version 0, extended auth `0x0002` (PAA).
* **TUNNEL_CREATE:** caps `0x3f`, fieldsPresent `0x1` (PAA cookie). The cookie is the **token text as UTF-16LE** (456 to 460 bytes for a 228 to 230 character token), length-prefixed (u16).
* **TUNNEL_AUTH:** the client name is the PC's FQDN (UTF-16LE), here `EASYRMM-W11.easyrmm-test.lab`.
* **CHANNEL_CREATE:** one resource, the port as a number, the target **label without the port** as UTF-16LE. rdpgw compares both with the token's host.

## Gate B: GO
The Hyper-V pre-connection blob reaches 2179 through the gateway, with CredSSP and a Windows account, in both FreeRDP (F-2) and mstsc (M-3, M-5e, M-3h1).

* The **first DATA frame** after the channel is created is the PCB, before any TLS bytes: `cbData` (u16, 92), then an RDP_PRECONNECTION_PDU_V2: `cbSize=92`, flags 0, version 2, id 0, `cchPCB=37`, then the GUID as UTF-16LE **with one NUL** (37 characters = 36 + NUL). A gateway or the agent guard can read the PCB from this frame.
* With `negotiate security layer:i:0`, the second DATA frame is a **TLS ClientHello directly**, with no X.224 connection request.
* mstsc showed the target's certificate prompt (name `EASYRMM-HV.easyrmm-test.lab`, not trusted) at level 2. At level 0 it does not.
* The Kerberos side connection (see H) also happens here, because the account is domain style (`EASYRMM-HV\user`). The 421 and the 404 answers did not stop the console from opening.

## Gate H: GO, one name
* mstsc's gateway connection (the one that does the WebSocket upgrade) is a **TLS 1.2 ClientHello with no ALPN extension**. Extensions, in order: 0 (SNI), 5, 10, 11, 13, 35, 23, 65281. There is no extension 16 (ALPN) and no 43 (supported versions). 18 cipher suites. The server picks `c02b` (ECDHE-ECDSA-AES128-GCM-SHA256). So the edge can offer `h2,http/1.1` on the name: mstsc never picks h2 for the tunnel.
* **Caveat, a second connection:** when the target logon is Kerberos capable (a domain style user name, the console case), mstsc opens a **separate TLS 1.3 connection to the gateway name with ALPN `h2,http/1.1`** (extensions 0, 5, 43, 13, 35, 10, 11, 16, 51, 49, 23, 65281, 45). It sends `POST /KdcProxy`, `User-Agent: kerberos/1.0`, `Content-Length: 247` (a KDC-REQ AS-REQ for `krbtgt` in the user's domain). With h2 chosen, my logger answered 421; with http/1.1, rdpgw answered 404. **Both times mstsc ignored it and the session still opened** (NTLM). It did not appear for the xrdp target with a plain user name. A third variant (M-4c, untrusted certificate) offered the TLS 1.3 hello without ALPN. So: the edge must answer `/KdcProxy` quickly (404 or 501) and never hang.
* This was one client build. A Windows 10 or older mstsc, or the Windows App, may differ (P-G6).

## M-4: authentication level and certificate prompts
| File | mstsc showed |
|---|---|
| level 2 (also what a file with no level gets) | the "identity of the remote computer cannot be verified" prompt: **Requested remote computer: `xrdp-spike01`** (the label, no port) against **Name in the certificate: `localhost`**, with the two errors (name incorrect, not trusted). Yes continues. |
| level 0 | **no prompt.** Connects. |
| level 0, gateway certificate from the untrusted root | **refused:** "This computer can't verify the identity of the RD Gateway "gw.rdgw-spike.test". It's not safe to connect to servers that can't be identified. Contact your network administrator for assistance." with OK and View certificate. The logger saw the TLS handshake and no request after it. Level 0 does **not** weaken the gateway check. |
| name-constrained root in `LocalMachine\Root`, EC leaf | accepted by mstsc as the gateway certificate. |

## M-5: signed files (D-G16)
Signature method: CMS (`openssl smime -sign -binary -noattr -nosmimecap`, DER) over the secure settings plus `signscope`, with the 12-byte header (`0x00010001`, `0x00000001`, length), UTF-16LE file with BOM, as `nfedera/rdpsign` does. The signing leaf had the codeSigning EKU and chained to the root in `LocalMachine\Root`.

| Variant | Result |
|---|---|
| RSA 2048 signer | banner **"Verify the publisher of this remote connection"** (amber), **Publisher: `gw.rdgw-spike.test`** (a link; the certificate's CN), plus "Remember my choices for remote connections from this publisher". Connects. |
| ECDSA P-256 signer | the same. **ECDSA is accepted, so the RSA signing certificate of D-G16 is not needed.** |
| `gatewayaccesstoken` and `username` **outside** the scope (they are not in rdpsign's list) | **honoured.** The token worked and the dialog showed "Password for ubuntu". |
| `GatewayAccessToken` and `UserName` **added to the scope** | valid signature, honoured. mstsc accepts the extra names. |
| a scoped line changed after signing | treated as **unsigned**: orange "Caution: Unknown remote connection", Publisher: Unknown publisher. Not refused. |
| `pcb` in scope (the default) | works (M-5e). |
| **`pcb` outside the scope, file signed** | **refused: "This RDP File is corrupted. The remote connection cannot be started."** So **PCB must be in `signscope`**; `server port` and `negotiate security layer` stayed in scope in that run. |

### Dialog texts (April 2026 behaviour; `RedirectionWarningDialogVersion` untouched)
1. **First run, once per Windows user:** "Opening Remote Desktop Connection. You are opening an RDP file which will establish a connection to another computer. Connecting to any remote system can expose your PC and data to security risks. Learn more." with a checkbox "I understand and allow RDP files to open on this device for my account" and OK (disabled until ticked) and Cancel.
2. **Every launch, unsigned:** orange "Caution: Unknown remote connection". Text: "This remote connection could harm the local or remote computer and may be used to steal passwords or files. We could not verify the publisher of this remote connection. Stop now unless you are certain you trust this connection. Contact your IT department if unsure." Then Publisher: Unknown publisher, Type: Remote Desktop Connection, **Remote computer** (the label), **Gateway server** (the name). Then "Allow the remote computer to access the following resources on my computer": Smart cards or Windows Hello for Business, WebAuthn (passkeys and security keys), Clipboard, Printers, **all unticked**; "Changes to these options apply only to this connection launch." Then "Use the following credentials to connect: Password for `<user>`" (from Credential Manager). Buttons Connect, Cancel.
3. **Signed and trusted:** amber "Verify the publisher of this remote connection", "Make sure that you trust the publisher before you connect", Publisher as a link, the same list, and the extra checkbox "Remember my choices for remote connections from this publisher".
4. **Errors:** a missing file: "Invalid connection file (path) specified". Corrupt (above). Gateway failures: "There was a problem connecting to the remote resource. Ask your network administrator for help." with See details: `Error code: 0x3000008`, `Extended error code: 0x0`.

## M-6: behaviour
* **Transport:** WebSocket in every run. `RDG_OUT_DATA /remoteDesktopGateway/ HTTP/1.1` with `Connection: Upgrade`, `Upgrade: websocket`, `Sec-WebSocket-Version: 13`, a key, `User-Agent: MS-RDGateway/1.0`, `Pragma: no-cache`, `Cache-Control: no-cache`, `Accept: */*`, `Host: <gateway name>` (no port), `RDG-Connection-Id: {GUID}`, `RDG-Correlation-Id: {GUID}`, `RDG-Auth-Scheme: PAA`, `RDG-Client-AppBuild`, `RDG-Client-Generation: Win32#10.0=7`. **No `Origin`, no `Sec-WebSocket-Protocol`, no `Authorization`, no cookie.** The first request is the upgrade (no 401 round trip). Server answers 101 with `Sec-WebSocket-Accept`.
* **Framing:** every WebSocket message is a binary frame (opcode 2, FIN) holding exactly **one** MS-TSGU packet. mstsc's largest frame was 739 bytes; rdpgw sent up to 4096 per frame.
* **Fallback:** when the upgrade is refused (400), mstsc falls back to **RPC over HTTP**: `RPC_IN_DATA` and `RPC_OUT_DATA /rpc/rpcproxy.dll?localhost:3388` on two connections. Stock rdpgw does not serve that. **G3 is WebSocket only; a front proxy must pass `Upgrade`.** Not G3 work.
* **Tunnels per launch:** **1** when there is no prompt (level 0). **2** when the target certificate prompt shows: the first tunnel is closed (CLOSE_TUNNEL) when the prompt appears, and a second opens after Yes (20 s in M-1, 59 s in M-3 because the operator waited). **Both carry the identical token bytes** (same SHA-256 of the cookie), with a new `RDG-Connection-Id` and a counter in the last bytes of `RDG-Correlation-Id`. rdpgw accepted both (it does not consume tokens). **A single-use token breaks the prompt case.** D-G6 is safe only with `authentication level:i:0`, and the token must stay valid for as long as an operator may sit on a prompt (stock: 5 minutes).
* **Timing:** from the Connect click to the first ClientHello about 0.85 s, to TUNNEL_CREATE about 0.05 s later (0.9 s in all). The credential prompt did not appear (cmdkey). A first-run dialog and the Connect dialog are the long part.
* **Keepalive:** mstsc sends a TSGU **KEEPALIVE (type 0x0D, 8 bytes) every 60 s** and an unsolicited **WebSocket Pong (opcode 10, empty) every 60 s**, about 1.4 s apart. Stock rdpgw sent no pings. An idle session therefore shows client traffic once a minute: `client_lost` should be about 3 minutes or more, not 30 s.
* **The cut** (logger closes the TLS connection mid-session, with a Windows target and with xrdp): mstsc shows the generic error `0x3000008`. **It made no new connection in the next 33 s**, so no re-send was seen (`autoreconnection enabled` was at its default). An abrupt network failure rather than a clean TLS close was not tried.
* **Errors the stock gateway can produce, as mstsc shows them:**
  * bad token: handshake and TUNNEL_RESPONSE, then close. rdpgw logged "Invalid PAA cookie". mstsc: `0x3000008`.
  * host does not match the token: rdpgw logged "Client specified host ... does not match token host". mstsc: `0x3000008`.
  * the cut: `0x3000008`.
  
  All three look the same to the operator, so the web UI and the audit must give the reason.
* **Credentials:** `TERMSRV/<label>` in Credential Manager, written by `cmdkey` as the user, is used by mstsc for a label and a domain style user. A stored credential for the label showed in the dialog as "Password for ...".
* **Target port in `full address`:** `full address:s:label:port` is accepted and the dialog shows the label only. The gateway gets the port as a number.

## What FreeRDP showed (CI relevance)
* `/gateway:g:<name>,access-token:<token>,type:http` works with a TLS 1.3 ClientHello with **no ALPN**, one tunnel, `RDG-Auth-Scheme: PAA`. It matches mstsc in structure; it is not mstsc.
* `/vmconnect:<ID> /d:<host> /sec:nla` through the gateway to 2179 reached the VM's console.

## Facts for the packages
* **G3 (protocol, replay):** WebSocket only; one packet per frame; PAA cookie is the token text in UTF-16LE inside TUNNEL_CREATE (extended auth 2 in the handshake); the token must be accepted on at least two tunnels per launch if the target prompt can appear, or the file must force level 0; accept the first DATA as a PCB V2 blob when the channel port is 2179; the identical-cookie second tunnel; keepalive every 60 s (and the pong); the generic client error means the server must record the reason itself; `/KdcProxy` answered 404/501 on the same name; RPC-over-HTTP fallback is out of scope.
* **G4 (edge and file):** ALPN may offer `h2,http/1.1` on the gateway name; answer `/KdcProxy`. Sign with ECDSA P-256 (no RSA certificate needed); signer chain must be trusted by Windows (the spike used a root in `LocalMachine\Root`; a public CA chain was not tried); put `PCB`, `Server Port`, `Negotiate Security Layer`, `Full Address`, `Alternate Full Address`, and the gateway names in the scope; the token and `username` can stay outside it. `full address:s:label:port` works. Labels are shown as the name to check.
* **G6 (web):** the operator will meet the one-time "allow RDP files" box and one dialog per launch with four unticked redirection boxes; tell them the dialog's wording, that a signed file shows the publisher, and that an error number `0x3000008` means a gateway refusal that the console explains.

## Not proven
* mstsc to HV1's own 3389 and to an installed Windows device.
* The RSA gateway certificate with mstsc.
* A signer that does not have the codeSigning EKU; a public CA chain; trust through Trusted Publishers policy.
* Reconnect after an abrupt network loss; mstsc from Windows 10 or older builds; the Windows App on macOS.
* Target credential prompt timing (no stored credential), and the NLA-failure retry (does it open a third tunnel).

## Cleanup (verified)
| Item | State |
|---|---|
| W1 root in `Cert:\LocalMachine\Root` (thumbprint `5EBEB7A833E1FA28502028178DC7EB289BCECB25`) | removed; 0 matching |
| W2 hosts line | removed; 0 lines with `rdgw-spike` (a trailing blank line from the add may remain) |
| W3 `C:\Windows\Temp\easyrmm-rdgw-spike` (.74 and HV1) | deleted on both |
| W4 tasks `EasyRMM-RdgwSpike-*` | 0 left |
| W5 `TERMSRV/*` credentials | deleted as the test user; `cmdkey /list` shows none for either account |
| W6 `HKCU\...\Terminal Server Client` | had no key for the admin account (nothing to restore); mstsc ran as the test account, whose profile was deleted |
| W7 RDP and firewall group | `fDenyTSConnections=1`, the three rules disabled, as found |
| W8 user `EasyRMM-RdgwSpike` | removed with its profile; session logged off |
| H1 user `rdgwspikehv` | removed; Hyper-V Administrators empty again; profile gone |
| `hv-win-a` | stopped, `clean` checkpoint restored, Off |
| `ProgramData\EasyRMM` on .74 | untouched, still present |
| Dev host | containers `rdgwspike-rdpgw`, `rdgwspike-xrdp` removed; images `rdgwspike-rdpgw:tmp` and `bolkedebruin/rdpgw:latest` removed; hosts line and Xvfb :97 removed; CA, leaf and signing keys, the test passwords and the rdpgw config deleted; the Go temp dir removed |
| Left behind | `rdgw/fb/Xvfb_screen0` (a framebuffer file) in the scratchpad: a `rm` of `fb/*` was denied by the safety check, so I did not remove it |

## Where things are
* Scratchpad `rdgw/`: `out/*.png` (screenshots), `out/*.jsonl` (logger events, tokens inside: **not for commit**), scripts (`f.sh`, `m.sh`, `mkrdp.py`, `mksigned.py`, `wsdec.py`, `tl.py`, `tc.py`, `export_fixtures.py`), `logger/main.go`.
* Repo, branch `feat/rdgw-spike`: `docs/notes/rdgw-spike-2026-12.md` (this note) and `server/internal/rdgw/testdata/captures/` (post-TLS streams for F-1, F-2, M-1, M-3 and M-6e with frames unmasked and the token replaced by a same-length dummy, plus `.rdp` fixtures).
* Screenshots worth keeping: `F-1`, `F-2`, `M-3-console`, `M-1c` (unsigned dialog), `M-5a-dlg` (signed dialog), `M-4c-final` (untrusted gateway), `M-5f-dlg` (corrupt file), `M-6a-details` (0x3000008), `M-1a` (first-run dialog).
