# feat/quickassist-splash

Branch `feat/quickassist-splash` from rc.39 (a1281a41). ADR-0080 is amended (2026-12-12); no new ADR.

## What is built

- **A window runner on Windows.** `agent/quickassist/splash`: a state machine (`Machine`, no GUI code, 99% covered) and
  a Win32 window (`window_windows.go`, pure Go through `x/sys/windows`, one thread, GDI painting, BUTTON and EDIT
  children). The runner's every message and question goes to it when `Options.UI` is set; nil keeps the terminal text
  (Linux, tests). The old MessageBox consent is gone.
- **No console.** A second Windows build, `easyrmm-quick-assist-windows-<arch>.exe` (`-H=windowsgui`), is made by
  `docker/server/Dockerfile` and served by `agents.Builds.ForRunner`. It is no agent build. It is not in
  `scripts/release/agents.sh`, so it is not a release asset and not signed (a follow-up with the signing path).
  Where a signed agent is served or the release's is withheld, the agent is the runner (console as before).
- **Support log.** `quick-assist.log` in the base folder (1 MB, then started over, mode 0600).
- **Branding.** `server/internal/quickassist/branding.go` (settings key `quickassist.branding`, no migration, so the
  99950 prefix is unused), console routes under `/api/v1/quickassist/branding`, the runner's signed
  `POST /api/agent/v1/qa/branding`, and `web/src/pages/quickassist/BrandingCard.tsx` in Settings, General.
- **MeshAgent before the accept.** `Manager.Stage` places the program and settings; `meshEngine.Prepare` downloads and
  verifies them while the session is `requested`; `Start` only starts the child.
- **Part A was already built** (`cc97ce6f`, `5cb07750`: end before cleanup, console push, MeshAgent disconnect on the row).
  Checked, not rebuilt: a new test shows the first end message arrives with no report while the folder still exists, and
  the splash's End session and window close take that path. The stale "Not done" line of ADR-0080 is corrected.

## Departures

- The consent window is always the default: the runner contacts the server only after Allow (an ADR-0080 rule), and the
  brand is fetched then.
- One consent covers both engines: the engine is chosen by the server after the consent.
- The UAC prompt comes before the splash: the program restarts itself elevated first, and the window opens in the
  elevated process (a user who declines UAC gets the window in the first process).
- The window build is unsigned and not a release asset (see above).
- A runner that is killed still takes `LostAfter` (10 minutes) to show lost; only a runner that can speak is instant.

## What the real-machine proof must show (Windows 11, after the release)

Screenshots of each state, from the file downloaded through a link, run by double-click, with no console window at any point:
1. the default splash (starting or connecting) with the EasyRMM mark;
2. the consent (Allow and Cancel), with the text readable and the window above others;
3. waiting for the technician, with the code; then the brand swapped in (set title, message and a JPEG logo in Settings first);
4. session active with **End session**; the end warning as a notice line;
5. the offer to keep EasyRMM (Install and Not now);
6. ending, then ended with what was removed; an error (an expired link) shown in the window;
7. a program with no ticket: the link-code box;
8. Cancel at the consent: nothing sent (the server shows no session); closing the window while waiting ends the session
   and the console's Active list drops it within a second;
9. MeshAgent's files are in the session folder while the request is still waiting, and nothing is running; `quick-assist.log` has the steps;
10. DPI 150% and 200%: text not clipped; a Windows 10 machine if one is available; both engines (MeshAgent and Direct).
11. the served file's SHA-256 equals the server's `easyrmm-quick-assist-windows-amd64.exe` (byte-identical, nothing patched in).

The window code has not run on Windows: it compiles and vets (`GOOS=windows go vet ./agent/...`), and its logic is tested
through the machine. Expect layout fixes from the screenshots.
