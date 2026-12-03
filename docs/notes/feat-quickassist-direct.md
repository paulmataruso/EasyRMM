# feat/quickassist-direct (ADR-0095, slices 0 to 4)

Based on `feat/quickassist-rest`. Migrations `92501_` and `92502_`.

## What changed (for the changelog)

* Quick Assist gets a second remote engine, **Direct**, for Windows: the runner
  captures the screen (DXGI desktop duplication, GDI where that is not available),
  sends the changed rectangles as JPEG over a WebSocket the server relays, and
  injects the technician's mouse and keyboard with SendInput. No second program is
  downloaded and no port is opened. MeshAgent stays the default and the fallback.
* The console has a canvas viewer for it, opening at once when a Direct session is
  accepted. It says when Windows shows a security prompt or the lock screen (no
  ad-hoc engine can drive those) and the consent text says so too.
* The engine is chosen per link, per organization (new permission
  `quickassist.engine.select`, organization administrators) and per platform
  (Settings, General). Everything ships as MeshAgent. An engine that cannot serve a
  computer falls back to MeshAgent, said on the session row and audited.
* Sessions show their engine and the time from the accept to the first picture.
* Server: `GET /api/agent/v1/qa/direct` (the runner's signed WebSocket),
  `GET /api/v1/quickassist/sessions/{id}/direct` (the console's),
  `POST /api/agent/v1/qa/engine` and `/qa/engine/fallback`,
  `GET|PUT /api/v1/organizations/{id}/quickassist/engine`, `engineDefaults` in
  `/quickassist/settings`.

## Security properties (each has a test)

The relay authenticates both ends per session (the runner by its device's signed
request and only for its own active Direct session; the viewer by permission, the
holder rule and the session), keys the stream by the session found in the
database, size-checks and direction-checks every message (`internal/qadirect`,
with a fuzz test), rate-limits input and the picture, closes both ends when the
session ends or the holder changes, and audits the view start and end with the
byte count. `server/internal/quickassist/direct_integration_test.go`.

## Proven where

* Tests: Go unit and integration (relay, selection, fallback, step times), the
  portable engine with fake capture and input, web (viewer, selection, settings).
* On the Win11 VM (172.16.0.62), run from a temp folder, nothing installed, all
  added files and the logon removed afterwards: the Windows tests of
  `agent/quickassist/direct` in an interactive session (GDI and DXGI both grab the
  screen; a mouse move moves the pointer). And a whole session with the real
  runner against a server on this host over TLS
  (`server/internal/quickassist/direct_vm_proof_test.go`, build tag `vmproof`, not
  part of CI): accept to first picture arriving at the viewer about 0.2 to 0.3 s
  (server-side steps: runner told 0.12 to 0.17 s, stream open 0.13 to 0.20 s, first
  picture 0.22 to 0.29 s after the accept), the picture of the real desktop
  (1280x800) received, a click on Start and typed keys arriving through the relay
  and acting on the desktop, and the session ending with a verified cleanup. The
  target was 5 s.
* Not measured: MeshAgent's time on the same VM for comparison (the numbers the ADR's
  slice 0 asked for); WAN links; several monitors; a high-DPI screen; the UAC and
  lock screens (stated limit).

## Not done

* Clipboard, file transfer, cursor shape, the always-on-top "being controlled"
  border, the user's pause hotkey, "Try the other engine" mid-session (ADR slices 3
  to 5, partly).
* Linux (X11 capture) and Wayland.
* Fuzzing is done for the framing parser only; no soak test, no independent
  threat-model review (slice 6).
* The WebSocket relay is per server process, like the console's session stream; a
  deployment with several server processes would need the runner and the viewer on
  the same one.
* Floors for `agent/quickassist/direct` (80) and `internal/qadirect` (90) are added to `scripts/ci/check-coverage.sh`; measured 91 and 100 in a scoped run. The scoped run could not measure `server/internal/httpapi/quickassistapi` (no tests of its own; the app package's HTTP tests cover the new routes), so run the full `make` coverage once before merging.
