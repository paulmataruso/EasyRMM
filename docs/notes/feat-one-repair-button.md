# feat/one-repair-button

## What changed (for the changelog)
- Repair is now in the device row's menu on every tree (right-click, "..." or the context-menu key), not only on the device page.
- After you press Repair the dialog stays open and shows each step and its result, live (EasyPatch install or link check, and every started repair's steps). The device page shows the same list; the three per-agent cards are gone.
- ADR-0069 amended (2026-12-03). No server, API, permission or audit change: the server's plan, `GET/POST /devices/{id}/repair-plan|repairs` and `device.repair_plan` already did the one-button logic (2026-11-26).

## Proven
- Vitest: `remoteRepair.test.tsx` (dialog steps, EasyPatch install result), `sameMenu.test.tsx` (Repair in the same menu on all six sections), tsc clean.
- Not run: the Playwright spec in `web/e2e/console.spec.ts` was updated but not run here (needs the e2e server). Nothing tried on a real computer.
