# feat/patching-bulk

## For the changelog
* Patching: restart devices outside the patch policy (`patch.force_restart`,
  Organization administrator and up): now, with a reason, a confirmation and a
  countdown for people signed in; its own audit record, `patch.force_restart`
  (`POST /api/v1/patching/restart/force`).
* Patching: remove an update and hold it in the organization in one step
  (`hold` on single, fleet and bulk removals): held first, then removed.
* Tagging many devices at once (`POST /api/v1/devices/bulk-tag`, Devices page)
  was already built; it is now documented.
* ADR-0030 amended (2026-12-03) for all three.

## Proven
* Integration tests (Postgres, fake engine): `TestForceRestart`,
  `TestRemoveAndHold`, with the existing restart, bulk and fleet tests.
* Console tests: the force restart dialog; the single remove dialog with hold.

## Not done
* Nothing proven on a real computer (no Windows test machine at the time).
* A forced restart is not offered for Patch all or a whole organization or
  site (devices are chosen, at most 100).
* The bulk-updates bar and the per-device dialog gained the hold option; the
  per-update page remove uses the same flag through the fleet action but has
  no separate console test.
