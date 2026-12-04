# ADR-0095: Quick Assist remote engines, a second and quicker engine chosen in the web UI

* Status: Accepted 2026-12-03. Owner answers recorded in "Owner decisions" below. Slices 1 to 5 built on `feat/quickassist-direct` (Windows and Linux X11); slice 6 partly built (framing fuzz, ceilings, soak test, measured on the Win11 VM; the independent threat-model review is not); slice 7 not built. See "What was built and decided in slices 3 to 6" below.
* Asked for by the owner (2026-11-30): "the time from the user click yes, till meshagent is ready, is longer than I want. We might need to research alternative remote access programs just for quick assist, we will keep meshagent, but I think we should offer a quicker alternative that can be selected in the webui."
* Builds on: [ADR-0080](0080-quick-assist.md) (sessions, runner, consent, cleanup), [ADR-0071](0071-our-meshagent-alongside-others.md) (a MeshAgent that is ours alone), [ADR-0059](0059-the-agents-websocket-channel.md) (the push channel), [ADR-0026](0026-rdp-sessions.md) / [ADR-0079] (gateway, permissions, step-up), [ADR-0007](0007-hash-chained-audit-log.md) (audit), [ADR-0020](0049-operators-sign-windows-agents.md) (signing on hold).
* Amends: ADR-0080 section "The MeshAgent for a session" (MeshAgent becomes one engine behind an interface, still the default).
* Order of work: the plan's piece A (ended session leaves the screens at once) and piece B (tuning MeshAgent's start, timestamps) come first. **This ADR is piece C, and its slices 0 and 1 are the measurement that piece B asks for, so the numbers decide how far slices 2 onward go.**

## Context

### How a session starts today, and where the time goes

From the code at `d76b6144` (estimates, **none measured yet**; slice 0 measures them):

| # | Step | Where | Estimate |
|---|------|-------|----------|
| 1 | Technician types the code and accepts | console | human |
| 2 | Runner learns of the accept at its next check-in | `session.go:54` `HeartbeatSeconds = 20`; `quickassist.go:268-276` | 0 to 20 s, mean 10 s |
| 3 | Download MeshAgent (about 5 to 8 MB) and its settings, verify two signatures | `mesh.go:55-80`, after the accept | 1 to 4 s |
| 4 | Write the `.msh`, start `meshagent connect` as a confined child | `meshagent.Manager.Install` | 0.3 to 1 s |
| 5 | MeshAgent makes its identity (key and certificate) on first start and connects to MeshCentral | MeshAgent | 2 to 6 s |
| 6 | Runner polls for the node id every 2 s, then `QAMesh` | `mesh.go:88-97` | 0 to 2 s |
| 7 | Console sees "Mesh connected" on its next poll | 3 s poll, `QuickAssistPage.tsx:105` | 0 to 3 s |
| 8 | Remote desktop opens through the gateway to MeshCentral, MeshAgent starts its KVM helper and sends the first frame | gateway, MeshCentral | 1 to 3 s |
| | **Total after accept** | | about 5 to 40 s, typically 15 to 25 s |

Steps 2, 3, 6 and 7 are plumbing that piece B removes (push on accept, download while waiting, 250 ms polling, push to the console). That leaves steps 4, 5 and 8 as the floor of **tuned MeshAgent: an estimated 4 to 9 s**, dominated by key generation and the MeshCentral hop. The owner's wish, "5 seconds or less from accept to a controllable desktop" (plan piece B), is borderline for MeshAgent even when tuned, and the dependence on a second program (download, identity, a separate server hop) is the part an engine of our own does not have.

### What an alternative must meet (from ADR-0080, ADR-0071 and the plan)

Quicker to first frame than tuned MeshAgent. No install; its own identity per session; verified cleanup. Self-hosted, no third-party relay. Reached through our TLS edge and gateway with our permissions, audit, step-up and session binding, and **no new public port if avoidable**. Browser viewer (the console is a web app). Windows first, then Linux. Keyboard, mouse, clipboard, several monitors; file transfer. A licence our licence check allows for a product that may also be sold. Cost of keeping it current.

### Two facts that shape every option

1. **UAC and the secure desktop.** The runner is started by the user, as the user, without installing a service (ADR-0080). A process that is not SYSTEM, and not a signed `uiAccess` binary in a trusted folder, cannot capture or inject input on the secure desktop (UAC prompt, Ctrl+Alt+Del, lock screen), even if elevated. This is true of every engine below when run ad hoc, **including MeshAgent in `connect` mode today**. So secure-desktop control is not a differentiator for an ad-hoc session. It is available only to an engine that runs as a SYSTEM service, which ADR-0080 forbids for sessions (a service is what we avoid). Stated limitation: the technician sees a black or frozen frame during a UAC prompt; the user must click it. A later opt-in, "the user approves an elevated start" (one UAC prompt at the start, the user's own click), would let the runner run elevated and handle elevated windows, still not the secure desktop. See Consequences.
2. **Code signing is on hold** (ADR-0020). SmartScreen already warns on the runner. An engine that downloads a *second* unsigned exe (MeshAgent, RustDesk, a VNC server) meets another warning or Defender heuristic and a reputation cost per file. An engine compiled **into the runner** adds none. This favours embedding.

## Candidates

Each was judged on the listed criteria. Licence facts were checked against the projects' own repositories (RustDesk client and community server AGPL-3.0; IronRDP MIT or Apache-2.0); the rest are well-known and must be re-verified by the licence check in slice 0.

### A. Our own engine in the runner: screen capture, input, a stream over our own channel (Go)

Capture with Windows Graphics Capture or DXGI Desktop Duplication, encode, send over a WebSocket (or WebRTC), inject input with `SendInput`. The viewer is a React component in the console using a canvas (JPEG/WebP tiles) or WebCodecs (H.264).

* **Start time.** Best. No download, no identity generation, no second process. Runner is already running and already holds an authenticated channel to the server (ADR-0059) from the consent window. On accept the server pushes "start engine"; the runner starts capture. First frame: capture init 50 to 150 ms, first keyframe or JPEG 50 to 200 ms, plus one network round trip. **Estimate 0.3 to 1 s after the accept reaches the runner**, so with the push channel about 1 to 2 s end to end.
* **Transport.** Two choices, both through our edge:
  * *A1: frames over a WebSocket relayed by the server* (we already depend on `github.com/coder/websocket`). Works wherever HTTPS works, no UDP, no TURN, no new port, trivially audited and rate-limited at the gateway. Head-of-line blocking makes it worse on lossy links; fine for support sessions on office and home links.
  * *A2: WebRTC with `pion/webrtc` (MIT)*, our server as signaling plus an embedded TURN (`pion/turn`, MIT) for NAT traversal, or WebRTC data channels only. Better latency under loss, adds UDP/TCP port(s) for TURN (violates "no new public port if avoidable" unless TURN-over-TLS 443 is multiplexed), ICE negotiation adds 0.3 to 2 s to the start, which erodes the advantage. **Decision: A1 first, A2 only if measurement shows A1's latency unacceptable.**
* **Encoding.** There is no good pure-Go H.264 encoder. Options: JPEG/WebP dirty-rectangle tiles with Go stdlib or `libwebp` (fast first frame, 1 to 3 Mbit/s for typical desktops, no dependency; chosen for v1); Windows Media Foundation H.264 encoder through syscalls (no cgo, hardware accelerated, but absent on some Server SKUs without the Media Experience feature); Cisco OpenH264 (BSD, patent licence only if Cisco's binary is downloaded; cgo; avoid).
* **UAC / secure desktop.** Same limit as every ad-hoc option (fact 1). Must follow the input desktop for ordinary elevated windows: the runner captures the user's interactive desktop and detects "secure desktop active" (`OpenInputDesktop` fails) to show the technician "waiting for the user at a Windows security prompt".
* **Viewer.** Browser, in the console, no plugin. Inherits our session, step-up and audit.
* **Security.** Smallest surface: no second program, no listener on the user's PC (the runner connects out). Per-session key by construction (the stream is bound to the session id and the technician's gateway ticket). The runner's consent window stays the only gate; clipboard and file transfer are separate consent toggles.
* **Licence.** All ours, plus MIT/BSD libraries. No copyleft consequence.
* **Maturity.** None; we write and maintain it. Capture and input on Windows is a few thousand lines of well-trodden code (reference: the open implementations of DXGI duplication in Go, `kirides/screenshot`-style code, are MIT). Multi-monitor, DPI scaling, cursor shape, clipboard, keyboard layouts and IME are real work. Linux needs X11 (XShm, XTest) and Wayland (xdg-desktop-portal plus PipeWire, which needs a user prompt of its own); Wayland is the weak spot, as for every engine.

### B. RustDesk, self-hosted `hbbs`/`hbbr`

* **Start time.** Runner downloads and starts a RustDesk client (about 20 MB, unsigned for us), which registers with `hbbs`, then the technician connects by id and password. Typical 3 to 8 s; hole punching often falls back to the `hbbr` relay. Not clearly quicker than tuned MeshAgent, and it adds a second unsigned exe.
* **Licence.** Client and community server are **AGPL-3.0**. Running them unmodified as separate programs that we download and launch, with our own code talking to them only over their network protocol or command line, is aggregation, not a derivative work, so our code stays under its own licence. Embedding RustDesk's code, or modifying and offering it as a network service, triggers AGPL source-offer obligations to every user of the service. Shipping the binary means we must offer its source and keep its notices (and the licence check's allow-list would need an exception). The commercial "Pro" server is a separate closed product; community server has no web console API for our gateway.
* **Self-hosted, NAT.** Yes, but it needs **new public ports** (21115 to 21119 TCP/UDP), outside our TLS edge, with its own key and its own audit, which our permissions and step-up do not see.
* **Viewer.** A native client the technician installs (the web client is in the paid Pro product). This breaks "technician is in the console", and our gateway cannot bind or revoke the session.
* **Windows/UAC.** Full secure-desktop control **only** when installed as a service; ad-hoc is the same limitation. Cleanup of its config and identity is a program we do not control.
* **Verdict.** Rejected: copyleft entanglement, native viewer, new ports, second unsigned exe, no gateway control.

### C. Apache Guacamole (`guacd`) with RDP to a temporary local account

* **Start time.** Runner would enable RDP, create a temporary local administrator-less user, open the firewall, and the server connects inbound. Needs inbound reachability to the user's PC, which a home NAT does not give, so a reverse tunnel is needed (our runner dials out and exposes 3389 through it, which is what the gateway's `tunnels.go` already does for RDP, ADR-0026). Home editions of Windows cannot host RDP. Start 3 to 10 s (enable service, account creation, profile creation on first logon of the new account, which takes 10 to 60 s on a fresh profile).
* **Worse: it is not the user's session.** RDP to a new account gives a separate desktop; the user cannot watch. To see the user's own desktop you must use RDP shadowing, which needs policy and is Pro/Server only. That defeats Quick Assist.
* **Licence.** Guacamole and `guacd`: Apache-2.0. Clean. (FreeRDP in `guacd` is Apache-2.0.) A fine dependency licence-wise.
* **Viewer.** Browser (HTML5, `guacamole-common-js`). Good.
* **Security.** Creating an account and enabling RDP on a stranger's PC is an invasive change the consent text would have to describe, and cleanup must reverse it perfectly. Rejected for Quick Assist, but **ADR-0026's existing RDP gateway remains the right tool for installed devices**.
* **Verdict.** Rejected for ad-hoc sessions.

### D. noVNC plus a bundled VNC server (TightVNC, UltraVNC, TigerVNC)

* **Start time.** Runner starts a VNC server in the user's session, listening on loopback, then tunnels it through our server to noVNC in the console. VNC server start is about 0.5 to 1.5 s (no identity step), after the download of one 1 to 3 MB exe. Estimate 2 to 4 s. Quick. Quality and performance are mediocre without a good codec, lag over WAN.
* **Licence.** TightVNC, UltraVNC and TigerVNC are **GPL-2.0-or-later**. Running an unmodified GPL program that we download and launch as a separate process is aggregation. We must then offer the source for the binary we distribute (a link to the upstream source and our build recipe), include their licence text in the product and the link page, and not link their code into ours. Commercial sale is allowed; the obligations are source offer and notices, not licence change for our code. If we modified or statically linked their code, our combined work would have to be GPL. noVNC itself is MPL-2.0 (file-level copyleft; modifications to noVNC files are published, our app files are not), usable.
* **UAC / secure desktop.** UltraVNC and TightVNC do handle UAC and the secure desktop **only as a SYSTEM service**. Run ad hoc as the user, same limitation as everyone.
* **Security.** VNC's native authentication (DES challenge, 8-character password) is weak. We would run it on loopback only, with a per-session random password, behind our gateway so it is never exposed. A listening socket on the user's PC (loopback) is reachable by other local processes: a local attacker could connect. Mitigated by the one-time password and loopback ACL, but a local-process exposure engine A does not have. The VNC server's clipboard and file transfer need separate handling.
* **Maturity.** Old and widely used; slow-moving; UltraVNC is the most maintained on Windows.
* **Verdict.** The best **third-party** quick option, but A beats it on start time, security and licence and does not add a download. Keep as a fallback if our capture proves unworkable on some SKU.

### E. Others found

* **IronRDP (Devolutions, Rust, MIT or Apache-2.0) with a WASM web client**: a client library, not a server for the user's session. It speaks RDP to an existing RDP server, so it has Guacamole's problem (needs the user's RDP, and shadowing). Not a fit for Quick Assist; interesting for the installed-device RDP gateway later.
* **WebRTC-based and cloud: Chrome Remote Desktop, TeamViewer, AnyDesk, Splashtop, Windows Quick Assist**: all depend on the vendor's relay or are closed. Excluded by "self-hosted only".
* **Sunshine/Moonlight, KasmVNC, Weylus**: GPL (Sunshine GPL-3.0, KasmVNC GPL-2.0) and aimed at game streaming or Linux X servers; the same aggregation rules as VNC, no advantage over A.
* **MeshCentral Assistant**: ruled out in ADR-0080 (own flags, tray, identity).
* **Windows Remote Assistance (`msra`)**: closed, inbound-NAT problems, no browser viewer.

## Options summary

| | A. Own engine (WS, JPEG/WebP; WebRTC later) | B. RustDesk | C. Guacamole + temp RDP | D. noVNC + TightVNC/UltraVNC | MeshAgent (tuned, default) |
|---|---|---|---|---|---|
| Estimated accept to first usable frame | **1 to 2 s** | 3 to 8 s | 10 to 60 s | 2 to 4 s | 4 to 9 s (tuned), 15 to 25 s today |
| Second program to download | **No** | Yes, 20 MB | No (uses Windows RDP) | Yes, 1 to 3 MB | Yes, 5 to 8 MB |
| Licence consequence | **None** (MIT/BSD libs) | AGPL-3.0, source offer, entangles if embedded | Apache-2.0, clean | GPL-2.0+ (server), MPL-2.0 (noVNC): aggregation, source offer, notices | Apache-2.0, already accepted |
| Self-hosted, our edge only | **Yes, no new port (WS)** | No: new ports, own relay | Yes via gateway tunnel | Yes via gateway tunnel | Yes (MeshCentral) |
| Browser viewer | **Yes** | No (native) | Yes | Yes (noVNC) | Yes |
| Sees the user's own desktop | **Yes** | Yes | **No** (new session) | Yes | Yes |
| UAC / secure desktop ad hoc | Not the secure desktop (same as all) | same | n/a | same | same |
| Local attack surface on user's PC | None (no listener) | Local service | RDP enabled, new account | Loopback listener | MeshAgent child |
| Maintenance cost to us | **High** (we own capture/input/codec) | Low but tracking AGPL | Medium | Low | Low |
| Linux | X11 yes, Wayland via portal | yes | xrdp, weak | x11vnc, GPL | yes |

## Decision (recommendation)

1. **Quick Assist gets an engine interface; MeshAgent stays the default engine.** Everything MeshAgent-specific in ADR-0080 moves behind it.
2. **The second engine is our own, "Direct" (option A1): capture, encode and input inside the runner, streamed over a WebSocket relayed by our server to a viewer in the console.** WebRTC (A2) only if slice-3 measurements justify the port and ICE cost.
3. **No third-party second program in v1.** RustDesk is rejected. noVNC with UltraVNC is the documented fallback, not built unless Direct fails on a platform, and ships only after the licence check gets an aggregation exception recorded in its own ADR.
4. **The measurements gate the build.** Slice 0 produces the time budget on the Win11 VM (10 runs per engine, per-step timestamps). If tuned MeshAgent (piece B) meets the owner's 5 s target, Direct is still built as an option but is not promoted, and its priority drops.

Why not make Direct the default: it is new code on the most security-sensitive path in the product and lacks years of hardening (multi-monitor, keyboard layouts, clipboard, Wayland). MeshAgent's cost is time; Direct's cost is correctness risk, so it earns its place by measurement and by an explicit choice in the UI.

## The engine interface

### Runner (`agent/quickassist/engine`)

```go
// Engine is one remote-control program or implementation for a session.
type Engine interface {
    ID() string                       // "meshagent" | "direct"
    // Prepare does everything that needs no technician: download and verify,
    // create the identity, open loopback sockets. Called when the session is
    // waiting for acceptance. Must not give any control to anyone.
    Prepare(ctx context.Context, s Session) error
    // Start is called on the technician's accept. It returns when a
    // controllable desktop exists, and reports Ready with timings.
    Start(ctx context.Context, s Session) (Ready, error)
    // Stop ends control at once (technician gone, user pressed End).
    Stop(ctx context.Context) error
    // Cleanup removes everything the engine made and returns the verified
    // report that goes into the signed cleanup message (ADR-0080, ADR-0071).
    Cleanup(ctx context.Context) (CleanupReport, error)
    Caps() Capabilities               // monitors, clipboard, files, secure desktop, input
}
type Ready struct { EngineRef string; Timings map[string]time.Duration }
```

`Prepare`/`Start` split is what lets download, signature checks and identity creation happen while waiting. For MeshAgent, `Start` is "give the node technician rights" (the security review in plan piece B decides whether it may start pre-accept with no rights; the interface supports both).

Rules every engine obeys: nothing is shared before Allow; per-session identity; confined child processes (`confine_*.go`); signed cleanup report; engine code never opens a listener reachable from the network.

### Server (`server/internal/quickassist/engine`)

```go
type ServerEngine interface {
    ID() string
    Available(ctx context.Context, org uuid.UUID, platform string) (bool, string)
    // OnAccepted is called by the session state machine; it tells the
    // runner (push, ADR-0059) which engine to start and returns the viewer
    // descriptor the console opens.
    OnAccepted(ctx context.Context, s *Session) (Viewer, error)
    // Attach connects a technician's viewer connection to the session's
    // stream through the gateway, after permission, step-up and binding.
    Attach(ctx context.Context, s *Session, tech Principal, conn Conn) error
    OnEnded(ctx context.Context, s *Session) error // remove the MeshCentral node / close relay
}
```

* `meshagent`: today's code, moved (`CreateMesh`, node rights, gateway to MeshCentral).
* `direct`: a relay. The runner opens `wss://<server>/api/qa/engine/<session>` (outbound, authenticated by the session's signed request), the technician's browser opens `wss://<server>/api/qa/view/<session>` with the gateway ticket; the server pumps frames runner to viewer and input viewer to runner, **applying the session's holder rule, permission `device.remote_desktop`, step-up, audit lines (`quickassist.view.start`, `.end`, bytes), and per-session bandwidth ceilings.** The server never decodes the pixels.

The wire protocol for `direct` is a small versioned binary framing, with message types: hello (capabilities, monitors, dpi), frame (monitor, rect, codec, bytes), cursor, input (pointer, key, wheel, clipboard when enabled), control (pause, quality, "secure desktop active"), bye. Specified in a follow-up spec file; the ADR fixes only that it is versioned and that the server checks only framing and sizes.

### Data model

`quickassist_sessions` gets `engine text not null default 'meshagent'` and `engine_ref text`, plus `ready_ms` and a JSON `timings` column (a small, always-on measurement, which is how we keep proving the time budget). The existing `mesh_node_id` stays for the MeshAgent engine.

## Selection in the web UI

Resolution order, narrowest wins, shown to the technician before the link is made and on the link page's server-side record (the user never chooses):

1. **Per link** (optional): "Engine: use my organization's default / MeshAgent / Direct" on the link form. Stored in `quickassist_links.engine` (null means inherit).
2. **Per organization**: Settings, Quick Assist, "Remote engine", values MeshAgent (default) or Direct. Stored with the organization's Quick Assist settings.
3. **Per platform**: platform default in the platform-administrator settings, per OS: Windows, Linux (`engine_default_windows`, `engine_default_linux`). Ships as MeshAgent everywhere.
4. **Availability and fallback**: an engine that reports unavailable (not built for that OS/arch, the runner's `Caps()` missing, Direct's WebSocket blocked by the user's proxy) falls back **to MeshAgent** with a visible note on the session row ("Direct unavailable: <reason>, using MeshAgent"), not silently. A technician may also switch an in-progress session's engine with "Try the other engine" (ends one, starts the other; a new consent in the runner is **not** required because the user's Allow covered "the technician's remote control", but the consent text names both engines so this is true).

Permissions: `quickassist.engine.select` (technicians with link creation may pick per link; organization and platform defaults need the administrator roles that own Quick Assist settings). Every change is audited. The session row and the ended-list entry show the engine and the measured accept-to-ready time, so the owner sees the comparison in the product itself. Console text: "MeshAgent: the proven default. Direct: starts faster, newer."

## Security and licence consequences

* **Consent and gating** unchanged: no capture, no input, no listener before Allow and the technician's accept with the code. The server enforces: the runner's stream is accepted only for a session in the `accepted` state and rejected when the session ends or the holder changes. The runner's consent window text is extended to name the engine's abilities (screen, input, clipboard when enabled, files when enabled) and to say what is **not** possible (it cannot control Windows security prompts).
* **Direct specifics**: encryption is the TLS of our edge end to end between runner and server and between server and browser; the server sees the pixels in transit (as it sees MeshCentral's relay today, ADR-0080) and does not store them; no recording unless a later ADR adds it. Input injection is limited to the runner's user session; the runner refuses input when the user presses a local "pause" hotkey or when the consent window's Stop is used; a visible always-on-top "being controlled by <name>" border shows while a technician is attached (also better than MeshAgent's behaviour). Clipboard and file transfer are separate toggles the **user** can switch off in the consent window.
* **Licence.** `direct` uses only our code and MIT/BSD/Apache dependencies (`coder/websocket`, optional `pion/*`, a WebP/JPEG encoder). **No AGPL or GPL code enters the product.** MeshAgent (Apache-2.0) is unchanged. If D (UltraVNC/TightVNC, GPL-2.0+) is ever added, it ships as an unmodified separate binary with the source offer, the licence text and a notice on the link page; our code is not linked to it. RustDesk (AGPL-3.0) is excluded, since a network-service AGPL obligation would reach the commercial offering. Slice 0 re-verifies each licence through the existing licence check.
* **Supply chain and signing**: the runner is one binary, so Direct adds nothing to download and no second signature or reputation to earn. Its code ships signed like the runner when ADR-0020 lands.
* **Abuse**: Direct's relay endpoint is authenticated per session, size- and rate-limited, and ends with the session; no listener on the server beyond our existing edge.
* **Rejected risk**: Direct cannot defend the user against a modified runner on their own PC (ADR-0080's threat model); it does not claim to.

## Slice plan

Each slice is mergeable on its own; the first two are measurement.

0. **Measure and verify (no product code).** Add per-step timestamps to the existing flow (they are piece B's and stay as the `timings` column); run 10 sessions each of today's MeshAgent flow on the Win11 VM (172.16.0.62); write the time budget table with real numbers. Record the licence check result for every candidate named here. **Gate: the numbers set the target and confirm that Direct is worth building.**
1. **Engine interface, MeshAgent behind it.** Refactor `agent/quickassist/mesh.go` and the server's MeshCentral parts behind `Engine`/`ServerEngine`; `Prepare` runs while waiting; data model columns; no behaviour change except tuning that piece B did. Tests: the existing Quick Assist integration tests unchanged and passing.
2. **Direct engine, Windows, view only.** Capture (Windows Graphics Capture with DXGI fallback), dirty-rect JPEG/WebP, the WebSocket relay on the server, the viewer component, "secure desktop active" indicator, the always-on border, consent text. Measure first-frame time against slice 0 on the VM.
3. **Direct input and clipboard.** `SendInput`, keyboard layouts and modifiers, clipboard behind the user's toggle, multi-monitor and DPI, cursor shape. Latency measurement; decide on WebRTC (A2) or a better codec from the numbers.
4. **Selection UI and fallback.** Per link, per organization, per platform settings; permission, audit, fallback to MeshAgent with a visible reason; engine and measured time on the session rows and the ended list; "Try the other engine".
5. **Files, Linux X11.** File transfer through the relay with the user's toggle; X11 runner (XTest; `GetImage` instead of XShm). Wayland deferred (portal prompt) and said so on the page. *Built.*
6. **Hardening and release.** Fuzz the framing parser; bandwidth ceilings; soak test; threat-model review (independent, as ADR-0080 had); a real-Windows run with 10 sessions timed; update ADR-0080's amended text; changelog; release candidate.
7. **Optional, only if measured need:** WebRTC transport, H.264 through Media Foundation, elevated-start option, UltraVNC fallback ADR.

## Consequences

* A second engine of our own costs ongoing maintenance of capture, input and codec code on two OSes; this is the real price of "quicker" and the reason the default stays MeshAgent and Direct is chosen explicitly.
* Neither engine handles the Windows secure desktop in an ad-hoc session. This is stated to the technician in the UI and to the user in the consent text. If the owner wants UAC and lock-screen control, that needs a different product shape (a temporary SYSTEM service, with the signing and consent consequences ADR-0080 avoided), as its own decision.
* The always-recorded `timings` column lets us keep measuring and catching regressions.
* ADR-0080 and ADR-0071 stay true: per-session identity, verified cleanup, confinement. Direct has nothing to isolate (no second program, no installed state), which simplifies ADR-0071's rules for it.

## What was built and decided in slices 3 to 6

Decided in review while building; each is meant to be changed by a later ADR, not silently.

**The "being controlled" border and the user's controls.** While a technician is attached, a red frame goes round every screen and a bar at the top of the main screen says who is controlling the computer ("<organization> support") and holds three switches that only the person at the computer can use: *Pause*, *Clipboard* and *Files*. The pause hotkey is Ctrl+Alt+P. The windows are always on top, take no focus, and the frame lets clicks through. The runner refuses to run Direct when the border cannot be shown (the session then falls back to MeshAgent). The technician cannot change a switch: the injector drops the technician's clicks inside the bar, and while paused it drops all input. *Pause* stops everything: no picture, no input, no clipboard, no file; the console says so. Clipboard and files are on by default, as the consent text says, and the user can switch either off at any moment.

**Clipboard (text only).** Never synchronised on its own: what the user copies is not sent to the technician unless the technician presses *Copy from the computer* (a password a user just copied must not leak), and the technician's text is put on the user's clipboard only when the technician presses *Paste to the computer*. Both work only while the user allows the clipboard. One message carries at most 256 KB of UTF-8 text.

**Files: the technician sends files to the user, not the other way round.** A file goes through the relay in chunks of at most 64 KB into the user's *Downloads* folder, in a folder named "EasyRMM Quick Assist", under the name the technician gave if it is a plain name (no folder, no Windows device name, nothing that would replace a file; a name that is taken gets " (2)"). Limits, enforced by the relay and again by the runner: 100 MB a file, 50 files and 500 MB a session, four at once, 8 MB a second. The runner answers each file (saved, refused or failed) and the server audits it (`quickassist.file.upload`: name, size, answer; never the user's local path). The end of every view is audited with the totals (files, bytes, clipboard messages). Taking files *from* the user's computer is not offered: there is no way to let the user choose a file without a file chooser the runner does not have, and offering the whole disk would break the consent the user gave. Received files stay when the session ends; the consent text says so.

**Cursor.** The pointer's shape is sent as one of thirteen standard shapes (arrow, text, hand, wait, working, cross, move, no, help and the resize shapes). A program's own drawn cursor shows as the arrow.

**Several screens and high-DPI.** The runner works in physical pixels on every screen and says each screen's scaling; the console shows "Screen 2 (1920x1080, 150% scaling)", lets the technician choose one screen (only that screen is captured and sent), and fits the picture to the window or shows it at full size (one picture pixel to one screen pixel, whatever the browser's own zoom).

**Try the other engine.** From Direct to MeshAgent, in the console, during the session: the runner ends Direct and starts MeshAgent, the server records the engine change (`quickassist.session.engine_fallback`, reason "the technician chose to try MeshAgent") and closes the Direct stream, and the console follows the session. The other way, from MeshAgent to Direct, is not offered: a MeshAgent session has its node and rights in MeshCentral, and the runner would have to take them apart while the technician is in the session; if Direct is wanted, end the session and start it from a link that chooses Direct.

**Linux.** X11 only: the screen is read with `GetImage` (not shared memory yet, so it costs more CPU than it could on a large screen), input is injected with XTest, the pointer's shape comes from XFixes, the clipboard is the X11 selection (text up to 200 KB), and the border and bar are drawn with override-redirect windows; Ctrl+Alt+P pauses. **Wayland is not supported, and the runner says why**: a Wayland desktop lets a program see the screen and send input only through its own permission portal, which asks the user and is different in each desktop; that route is not built. A Wayland computer uses MeshAgent, and the session row says "this desktop uses Wayland ...".

**The relay is per server process.** The server's WebSocket relay keeps a session's two ends in the memory of the process that accepted them, like the console's session stream. With one server process, which is how EasyRMM is deployed, this is complete. A deployment with several server processes behind one address needs both connections of a session to land on the same process: a load-balancer rule that keys on the session (the viewer's URL carries the session id; the runner's signed request names its device, which the session names), or a shared message bus between the processes, which is not built and would have to carry video (PostgreSQL's NOTIFY, limited to 8 KB a message, is not a fit). It was not made to work across processes because that is a bus, not a small change. Without it, a viewer that lands on another process than the runner is connected but sees no picture, since that process has no runner to ask; the console's "Reconnect" tries again.

**Soak and hardening.** The framing parser is fuzzed (also the file and clipboard messages); the relay has byte and rate ceilings in both directions; an hour of streaming on the Win11 VM was measured (flat memory and handles, about a quarter of one core at 1080p with a moving picture; numbers in the notes of `feat/quickassist-direct`, in the history of 1.0.0-rc.14). On the same VM MeshAgent alone needed a median of 7.0 s from its start to its node identity (5.8 to 7.7 s, before any download or server round trip), and Direct's first picture came 1.0 to 1.15 s after the accept with the runner's real polling (0.3 to 0.7 s when it polls faster). The independent threat-model review that ADR-0080 had is still to be done before a release.

## Owner decisions (answered 2026-12-03)

1. Target: 5 seconds or less from the technician's accept to a controllable desktop. Counted from the accept.
2. Accepted: no ad-hoc engine drives UAC prompts or the lock screen. The UI says so in plain words.
3. Accepted: licence rule as stated. No AGPL or GPL code embedded or modified.
4. Per-link engine choice: yes, with organization and platform defaults. MeshAgent stays the default and the fallback.

## References

* RustDesk repositories (client and community server, AGPL-3.0): <https://github.com/rustdesk/rustdesk>, <https://github.com/rustdesk/rustdesk-server>
* IronRDP (MIT or Apache-2.0): <https://github.com/Devolutions/IronRDP>
* Apache Guacamole (Apache-2.0): <https://guacamole.apache.org>
* noVNC (MPL-2.0): <https://github.com/novnc/noVNC>; TightVNC and UltraVNC (GPL-2.0+)
* pion/webrtc and pion/turn (MIT): <https://github.com/pion>
* Plan: `/var/tmp/easyrmm-plan/PLAN-2026-11-26.md`, "Later: Quick Assist, faster to end and faster to start"
