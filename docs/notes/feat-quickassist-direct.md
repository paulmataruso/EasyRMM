# feat/quickassist-direct (ADR-0095, slices 0 to 6, partly)

Based on `feat/quickassist-rest`. Migrations `92501_` and `92502_` (no new migration in the second pass).

## What changed (for the changelog)

* Quick Assist gets a second remote engine, **Direct**, for Windows and Linux with
  X11: the runner captures the screen (Windows: DXGI desktop duplication, GDI where
  that is not available; Linux: X11 `GetImage`), sends the changed rectangles as
  JPEG over a WebSocket the server relays, and injects the technician's mouse and
  keyboard (Windows `SendInput`, Linux XTest). No second program is downloaded and no
  port is opened. MeshAgent stays the default and the fallback.
* The console has a canvas viewer for it, opening at once when a Direct session is
  accepted. It says when Windows shows a security prompt or the lock screen (no
  ad-hoc engine can drive those) and the consent text says so too.
* **Being controlled** (second pass): while a technician is attached, a red frame
  goes round every screen and a bar at the top of the main screen names who
  controls the computer. The bar holds the user's own switches: *Pause* (also
  Ctrl+Alt+P), *Clipboard* and *Files*. The technician's clicks on the bar are
  dropped, so only the user changes a switch. Pause stops picture, input, clipboard
  and files. Direct does not start when the border cannot be shown.
* **Cursor shape** follows the computer's (13 standard shapes).
* **Several screens and high-DPI**: the console chooses one screen (only that one is
  captured and sent), shows each screen's scaling, and shows the picture fitted or at
  full size. The Windows runner works in physical pixels on every screen.
* **Clipboard (text)**: *Copy from the computer* and *Paste to the computer*, only
  while the user allows it, never automatically, up to 256 KB.
* **Files**: *Send a file* puts files into the user's Downloads folder
  ("EasyRMM Quick Assist"); 100 MB a file, 50 files and 500 MB a session; each file
  is answered by the computer and audited (`quickassist.file.upload`); the end of a
  view is audited with file and clipboard totals.
* **Try MeshAgent** during a Direct session: the runner ends Direct and continues
  with MeshAgent; the server records the change and closes the Direct stream.
* **Linux X11**: capture, input, clipboard, cursor, the same frame and bar. Wayland
  is refused with its reason (the permission portal is not built), and the session
  uses MeshAgent.
* Sessions show their engine and the time from the accept to the first picture.
  An engine is chosen per link, per organization (permission
  `quickassist.engine.select`) and per platform (Settings, General); everything ships
  as MeshAgent; an engine that cannot serve a computer falls back to MeshAgent, said
  on the session row and audited.
* Server: `GET /api/agent/v1/qa/direct` (the runner's signed WebSocket),
  `GET /api/v1/quickassist/sessions/{id}/direct` (the console's),
  `POST /api/agent/v1/qa/engine` and `/qa/engine/fallback`,
  `GET|PUT /api/v1/organizations/{id}/quickassist/engine`, `engineDefaults` in
  `/quickassist/settings`.
* Fixed while proving it on the VM: the runner's WebSocket read limit was too small
  for a file chunk or a clipboard text (the stream would have ended on the first
  file); the Windows COM calls passed addresses of local variables through a helper
  that did not keep them off a moving goroutine stack (an access violation or a nil
  result in the first picture, seen twice).

## Security properties (each has a test)

The relay authenticates both ends per session (the runner by its device's signed
request and only for its own active Direct session; the viewer by permission, the
holder rule and the session), keys the stream by the session found in the
database, size-checks and direction-checks every message (`internal/qadirect`,
with fuzz tests for the framing and the meter), rate-limits input, picture and files,
meters files and clipboard (ceilings per file, per session, four at once), closes
both ends when the session ends or the holder changes, and audits the view start
and end (bytes, files, clipboard messages) and each file. The runner checks every
message again, keeps a file under a safe plain name that never replaces another
file, and refuses everything while the user has paused or switched a thing off.
`server/internal/quickassist/direct_integration_test.go`,
`agent/quickassist/direct/*_test.go`.

## Proven where

* Tests: Go unit and integration (relay, files, clipboard, selection, fallback,
  step times), the portable engine with fake capture and input, web (viewer,
  selection, settings, the wire format).
* **On the Win11 VM (172.16.0.62)**, run from a temp folder in an RDP desktop
  session, nothing installed, everything added removed afterwards, the installed
  agent untouched:
  * The Windows tests of `agent/quickassist/direct` in the desktop session (GDI and
    DXGI grab the screen; a mouse move moves the pointer; the border shows and hides;
    the clipboard round-trips; the bar is protected from injected clicks).
  * A whole session with the real runner against a server on this host over TLS
    (`server/internal/quickassist/direct_vm_proof_test.go`, build tag `vmproof`, not
    part of CI), at 100 % and at 150 % screen scaling (1280x800 and 1920x1080): first
    picture 0.34 to 0.69 s after the accept (poll 500 ms); the red frame and the bar
    in the picture; the cursor shape changing to text and hand over a window of
    the proof's own; a click, typed keys and a Ctrl+V of the technician's clipboard
    text (with accents and Japanese) arriving in a text box; the clipboard read
    back; a 300 KB file saved with the same SHA-256; the user's Ctrl+Alt+P stopping
    the picture and the input and resuming; the technician's click on the user's bar
    changing nothing; the user's click on the bar switching the clipboard off for the
    technician; the technician's "Try MeshAgent" ending the stream with the reason
    and recording the engine change; the cleanup verified.
  * The soak: SOAK_PLACEHOLDER
  * MeshAgent on the same VM: MESH_PLACEHOLDER
* On Linux (this host, a virtual X server, Xvfb): capture, XTest input, the border
  and bar (screenshot taken through the engine's own capture), a click on the bar's
  switches, the clipboard between two connections, the pointer's shape, two screens
  as RandR monitors, and a whole session; Wayland refused.
* Not proven: a real second screen on Windows (the VM has one; two screens are
  tested with fakes on Windows and with RandR monitors on X11); the UAC and lock
  screens (stated limit); WAN links; Linux on a real desktop (only a virtual X
  server); keyboard layouts other than the VM's.

## Not done

* **MeshAgent to Direct** during a session (the reverse of "Try MeshAgent"): a
  MeshAgent session has its node and rights in MeshCentral; see the ADR.
* **File download from the user's computer**: not offered on purpose (ADR).
* **A program's own drawn cursor** shows as the arrow (WinForms' built-in hand is
  one; the system hand is shown as a hand).
* **Linux XShm** (shared-memory capture) and Wayland (portal); X11 capture is full
  frames, so it costs more CPU than it could.
* **The independent threat-model review** (slice 6) and the ten timed real-Windows
  runs of slice 0/6 on the MeshAgent side: see the MeshAgent line above.
* **The relay is per server process**, like the console's session stream; the ADR
  says what a multi-process deployment needs (sticky routing on the session, or a
  bus that carries video). Not made to work across processes: that is a bus, not a
  small change.
* **Coverage**: the floors for `agent/quickassist/direct` (80) and `internal/qadirect`
  (90) hold in a scoped run (86 % with Xvfb, 97 %); CI now installs Xvfb for the
  X11 tests (`.github/workflows/integration-tests.yml`); without it the X11 tests
  skip and the package falls to about 45 %, so run `make test-integration` with
  Xvfb installed. `server/internal/quickassist` measured 80 % (floor 75).
* `agent/quickassist/easypatch_windows.go` has one gosec G703 finding (an `os.Stat`
  of a path built from `%ProgramData%`) that was already on `main`; it is not in the
  Direct files and was left alone.
