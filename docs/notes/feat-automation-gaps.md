# feat/automation-gaps (ADR-0093 amended)

## For the changelog
- Automations: device triggers now fire. `device_added` (enrollment, approved
  request), `device_removed` (removal, confirmed uninstall), `device_offline`
  (agent missed three check-ins, announced once) and `device_online` (first
  check-in after an offline announcement). The "Not firing yet" warning in the
  builder is gone; each device trigger now says when it starts.
- Automations: a run waiting in a delay now survives a server restart. It is
  stored as a `waiting` execution and resumed within a minute of its time,
  on one server only. History shows such runs as "waiting".
- Automations: no "create ticket" action exists, and none is offered. The ADR
  said it waited for a ticket system; it now says so plainly.

## Decisions
- Create ticket: EasyRMM has no ticket system and no PSA connector. The ADR
  only said the action "waits"; the UI, API and engine never offered it, so
  there was nothing to remove but the ADR's wording. Mail to a PSA's inbox is
  already `send_email`. Wiring it to the webhook/notification channels was
  rejected: they are alert delivery, not a ticket API, and a fake "ticket"
  would mislead.
- Delays: no timers at all. Park the run (state, resume time, nodes still to
  visit) and resume from the minute tick and at start with
  `FOR UPDATE SKIP LOCKED`. A delay can end up to a minute late.
- Offline detection: `devices.offline_announced_until` claims each quiet spell
  once (also across servers) and makes "online" fire only after an announced
  offline. Existing quiet devices are marked announced by the migration. The
  engine announces nothing for 5 minutes after it starts.
- Added/removed are raised in the agents service after commit. Not raised:
  Quick Assist devices, MeshCentral-only devices, duplicate-device merges.

## Changed
- `server/migrations/90001_automation_durable_delays.sql` (renumber at
  integration).
- `server/internal/automation`: `resume.go`, `devices.go`, `engine.go`.
- `server/internal/agents`: `OnDeviceEvent` hook; emits in enroll, approval,
  removal, heartbeat. `server/internal/app/automation.go` wires it.
- `web/src/pages/automations`: hints instead of the warning, `waiting` states.

## Proven
- Integration tests (real Postgres): parked run resumes after the delay, not
  before; two engines resuming together continue it once (script runs once);
  second delay and a parallel branch survive; a workflow turned off fails the
  waiting run; event record round trip; a workflow with a device trigger runs
  when the event is emitted; offline announced once per quiet spell; agents
  emit added, online (only after an announcement), removed once each.
- Web: automation page tests (18) and `tsc --noEmit`.
- Not run on a real computer or the Win11 VM.

## Not done
- Coverage floors were not re-measured (agents floor is 87; the new code is
  covered by the tests above). The repo has no `npm run lint` script.
- No Playwright e2e run.
- The ADR status line was updated; no operations page exists for automations.
