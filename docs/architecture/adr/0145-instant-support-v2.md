# ADR-0145: Instant Support v2 — intake, the control window, the runner app, and tech-issued codes

- Status: accepted
- Date: 2027-01-02
- Deciders: Paul Mataruso (owner)
- Amends: [ADR-0080](0080-quick-assist.md) (the runner, splash, consent and session code), [ADR-0095](0095-quick-assist-remote-engines.md) (the Direct engine, its viewer and the red overlay), [ADR-0144](0144-instant-support-portal.md) (the public Instant Support page)

## Context

Instant Support shipped in rc.65 (ADR-0144). The owner asked, from running it, for a
set of refinements across the three surfaces: the public page, the technician's control
window, and the program the caller runs. Each is small on its own; together they are one
coherent pass, recorded here.

The owner's words, grouped:

- **Public page.** "Remove 'What do you need help with?' Remove Phone, Remove Company.
  Add First Name and Last Name. The top part where it says your IT provider. Make that a
  simple template that can be branded. By default it has the EasyRMM logo."
- **Control window.** "The window that shows the user's screen should be able to open in a
  new tab or window (window is the default). 100% need to support dynamic screen resizing
  and resolution. The box that holds the user's screen is ugly — why can't it look pretty
  much exactly like the window that opens for the mesh agent. The red bar at the top, we
  need to be able to set what it says and let us type variables, e.g. 'Connected with
  %username%'."
- **Runner app.** "The remote support app on the user's side should be dark mode by
  default and match the EasyRMM theme and colors. It should also be brandable."
- **A second pairing mode.** "Right now the user gives me the code to enter. I want, under
  settings, the exact opposite: the user loads the app, and I give them a code."

## Decisions

### A. The public page captures a first and last name only

The intake form drops Company, Phone and "What do you need help with?" and carries **First
name** and **Last name**, both required. The link columns follow: `00243` replaces the four
`intake_*` columns added in `00242` (name, company, phone, issue) with `intake_first` and
`intake_last`. The request's display name is "First Last"; the request notice names the
caller and nothing they were not asked for. The brand header shows the **EasyRMM logo by
default** (the product logo, inline SVG, no configuration) and the administrator's uploaded
logo and title when set — one small brandable lockup, no "your IT provider" text fallback.

### B. One control window, shared with the MeshAgent remote desktop

The Direct engine's viewer (`web/src/pages/quickassist/DirectViewer.tsx`, a modal) is
rebuilt on the **same shell** the MeshAgent device desktop uses
(`web/src/pages/devices/RemoteSessionPage.tsx`): a full-height page with a real toolbar
(name + online dot, engine/monitor switch, reconnect, end), native fullscreen, and a
full-bleed black stage. The shared chrome lives in one component both pages render, so the
two remote-desktop windows look and behave alike (coherence).

- **B1 — its own window.** The "View screen" action opens the viewer in a **separate
  browser window by default** (`window.open`), with a "new tab" option, onto a standalone
  route (`/quickassist/sessions/:id/screen`). If the window is blocked the page falls back
  to opening it in place.
- **B2 — dynamic sizing and resolution.** The viewer sizes the canvas from a
  `ResizeObserver` and the window resize, keeping aspect and fit. The agent re-sends its
  `Hello` (monitor list and dimensions) whenever the user's resolution or monitor layout
  changes mid-session; the viewer re-fits to the new dimensions instead of freezing at the
  size captured once at connect.

### B4. The red overlay bar's text is an administrator template

The Direct engine's on-screen overlay (the red border and the bar on the user's screen,
ADR-0095) takes its bar text from a **template** the administrator sets, with variables
substituted at session start: `%technician%` (who is controlling), `%user%` (the signed-in
user on the controlled computer), `%computer%` (its hostname) and `%company%` (the brand
title). The default is `%technician% is controlling this computer`, which reproduces
today's text. A blank or unresolved template falls back to the default; the bar is always
red and always present (it is a safety signal, not a brand surface).

### B5. The runner app is dark by default, themed and brandable

The splash window (ADR-0080) defaults to a **dark theme that matches the EasyRMM console**
(dark slate surfaces, the product's blue accent), instead of the white background it paints
today. The administrator may set a `theme` (`dark` default, or `light`) and an `accent`
colour; with the existing title, message and logo, that is the brand of the user-facing
app. The non-Windows terminal runner is unchanged (it has no window).

### C. A tech-issued code mode ("the user loads the app, I give them a code")

A new global option, **code from technician** (off by default), inverts the session code
(ADR-0080). It is a per-session snapshot, taken at enrolment, so changing the setting never
strands a running session.

- **Default (today):** the runner mints the six-digit code and shows it; the user reads it
  to the technician, who types it to accept.
- **Code-from-technician:** the runner shows no code at consent; after the user clicks
  Allow it enrols (carrying, but the server ignoring, its code), and waits. The technician
  opens the request and accepts with **no typed code**; the server mints the code, stores
  its hash on the session, records the accepting technician, and returns the plaintext
  **once, to that technician's console only**. The user types the code the technician reads
  to them into the runner's input box; the runner submits it; the server compares it to the
  stored hash and, on a match, makes the session active. Three wrong entries decline the
  request with `code_failed`, exactly as a wrong typed code does today.

Both directions keep ADR-0080's guarantee: no remote control before the user clicks Allow
**and** a six-digit code crosses a side channel (spoken on the phone). Only the direction
of who speaks and who types changes. The console never learns the code in the default mode;
in code-from-technician mode it learns it only for sessions that technician is accepting.

## How the runner learns the mode and theme

`QABranding` (signed, fetched after enrolment) still carries the title, message and logo.
A new **unsigned** `POST /api/v1/quickassist/config` returns the small, non-secret session
configuration — `theme`, `accent`, `banner` and `codeFromTech` — which the runner fetches
before consent so it can theme the window early and decide code-versus-input before it
enrols. A failed fetch leaves the safe defaults (dark theme, default banner, code-from-user).

## Storage and wire

- `quickassist.branding` (one `settings` row) gains `theme`, `accent` and `banner` beside
  the title, message and logo; it is the appearance of the user-facing app and overlay.
- `quickassist.session` (a new `settings` row) holds `codeFromTech`; room for later
  session behaviour.
- `quick_assist_sessions` gains `code_from_tech boolean` (the enrolment snapshot). Its
  `session_code_hash` is null until a code exists (always at enrolment in the default mode;
  at accept in the tech-issued mode).
- New runner call `POST /api/v1/quickassist/runner/code` (signed) submits the user's typed
  code. `QAState` gains `awaitingCode` (the technician has issued a code; show the input).
  `Accept` returns the minted code in the tech-issued mode.

## Consequences

- The two remote-desktop windows share one shell: less duplicated markup, one place to
  improve the chrome, and the Direct viewer inherits fullscreen and a proper toolbar.
- The overlay text is configurable without weakening the safety signal (still red, still
  present, default unchanged).
- The tech-issued code mode is opt-in and leaves the default flow and its guarantees intact.
- The `00243` column change is safe to deploy in place: the portal is off on the host and
  the `intake_*` columns hold nothing yet.

## Alternatives considered

- **A nullable organization for portal requests** was rejected in ADR-0144 and stays
  rejected; nothing here revisits the org-less model.
- **A second remote stack** for Instant Support was rejected in ADR-0144; this ADR keeps
  the one shared engine and only changes its surfaces.
- **Storing the banner and theme per organization** — rejected; Instant Support is org-less
  and the branding is already one per server (ADR-0080, amended), so session appearance is
  one per server too.
