# ADR-0144: Instant Support, a break-fix front door for Quick Assist

* Status: Accepted (2027-01-01). Built; proven on the test database's
  integration suite. Untried on a real end user's computer until the owner's
  host serves it.
* Asked for by the owner on 2027-01-01 (binding): "For the quick asssit
  module, I suport a lot of break fix clients. I would like a landing page
  that I can send those clients to, to start remote support. It would be
  really awesome if most of it could be done though the browser, if they do
  have to donwload someething, I want it to be as small as possable. ... My
  inspiration is coming from like teamviwer quicksupport. This is a seperate
  product from the normal quick assist." He then said, of reusing Quick
  Assist, "Yah you can reuse anything from that if you need to." Everything
  below that is not his words is the writer's call, marked *decided in build*.
* Builds on: [ADR-0080](0080-quick-assist.md) and
  [ADR-0095](0095-quick-assist-direct-engine.md) (the Quick Assist link,
  ticket, run-once runner and engines this reuses wholesale),
  [ADR-0020](0020-code-signing.md)/[ADR-0049](0049-code-signing-revisited.md)
  (code signing on hold, so the runner is unsigned),
  [ADR-0007](0007-hash-chained-audit-log.md) (audit),
  `server/internal/devscope`, the `notices` table and its notification rules.

## Context

Quick Assist (ADR-0080) already does the hard part: a consent-gated, run-once
program that installs nothing, shows a six-digit code, and gives a technician
the screen until the window closes. But it begins with a technician: the
technician makes a link in the console and sends it to one person. A break-fix
shop fields calls from people it has no link for yet. The owner wants a
standing page he can publish once — on a website, in an email signature, on a
"Get help" button — that a caller opens themselves to start a session, the way
TeamViewer QuickSupport works. He calls it a separate product from Quick
Assist, and he wants the download as small as it can be.

## Decision

Instant Support is a thin front door onto the Quick Assist engine, not a second
engine. It adds a standing public page and a one-step start; everything after
the user clicks is Quick Assist unchanged.

* **One public page, server-wide** (*decided in build*, mirroring the
  one-brand Quick Assist model): `GET /support`, a branded landing page served
  by the same standalone template machinery as the Quick Assist page, under its
  own relaxed CSP (`img-src 'self'` for the shared logo, `form-action 'self'`
  for its form, nothing else). It shows the shared Quick Assist splash
  branding — no separate logo upload — plus an administrator-set headline and
  message, and a short "who are you" form.
* **The start is one POST.** `POST /support/start` carries the caller's
  self-reported identity (name, company, phone, issue) and the chosen system. The
  server mints one Quick Assist *one-time* link for the configured
  organization, already in state `used`, never a test link, flagged `portal`,
  with the identity written onto the link row; it signs that link's ticket and
  returns the same run-once runner with the ticket appended as its trailer. The
  download is therefore byte-for-byte the Quick Assist runner — the smallest
  program there is, because it is the one that already exists. No second binary
  is built.
* **Identity rides the link, not the wire.** Because the identity is columns on
  the signed link, not a field the runner echoes, the caller cannot alter it
  after the fact, and the session the runner enrolls inherits it. The console
  shows it on the request and in the accept dialog — named, never trusted: the
  page and the dialog both say to treat it as the caller's own words and to call
  the number back to verify.
* **Nothing is left behind by an idle download.** The session and the
  technician's alert appear only when the runner actually enrolls after the user
  consents, exactly as for a Quick Assist download. A page visitor who never
  runs the program leaves only an unused one-time link that expires.
* **The technician is told.** On enrollment of a portal link, Enroll opens a
  `quick_assist_request` notice (guarded by `devscope.Allowed`, the same guard
  as every other automatic action), so an ordinary notice notification rule can
  reach the technicians without anyone watching the console.
* **Off by default; enabling is the acknowledgment.** The portal is a JSON row
  in `settings` (`quickassist.portal`), edited only with the platform-wide
  `settings.manage` permission, like the Quick Assist branding. It is off until
  an administrator turns it on and chooses the organization its sessions land
  under. Turning it on is the administrator's acknowledgment that the same
  unsigned runner now goes to self-selected callers — which is why portal links
  are forced non-test (a test link could never be accepted; ADR-0080's test
  rule requires the accepter to be the link's creator, and the portal has none).

## Consequences

* **It looks like a tech-support scam, because that is the shape of the
  thing.** A standing page that hands a stranger a remote-control program is
  what a scammer runs too. We cannot design that away, only narrow it: the page
  leads with "only continue if *you* contacted us," the organization is named,
  the runner still requires explicit consent and still shows a code the caller
  reads out, and the whole session is audited. The owner's break-fix model is
  exactly the legitimate version of this flow.
* **SmartScreen still warns.** Signing is on hold (ADR-0020/0049), so the
  unsigned runner trips SmartScreen and the browser's download warning. The page
  says so plainly and tells the caller to verify the server address shown in the
  program. When signing lands, this improves with no portal change.
* **macOS is not served.** The Quick Assist runner is Windows and Linux only,
  so the portal is too. No new gap; the same one.
* **Single page, single organization, for now** (*decided in build*). One
  server-wide portal filing into one organization matches the owner's ask and
  the one-brand Quick Assist precedent. Per-site pages, a PIN gate, or a
  separate portal brand are future work, not P1.
* **Reversible.** Turning the portal off stops the page at once; it mints no
  schema beyond five nullable columns on `quick_assist_links` and one settings
  row.
