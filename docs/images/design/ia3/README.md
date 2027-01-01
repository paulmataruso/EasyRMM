# Console layout second pass — visual pass 1 (impeccable)

Before/after captures for the ADR-0143 part-2 visual pass (PR that adds them).
Generated from the console's production build with fictional demo data, by
`web/screenshots/ia3-visual.spec.ts`:

```
cd web && npm run build
EASYRMM_IA3_OUT=<dir> npx playwright test -c playwright.screenshots.config.ts ia3-visual
```

- `security-tab-before.png` / `security-tab-after.png` — a device whose Windows
  module (Defender) is switched off for its site. Before, the Security tab
  vanished from the strip and its "turn it on" page was reachable only by URL;
  after, the tab stays, marked "Off", so the page is a click away.
- `channels-empty-before.png` / `channels-empty-after.png` — the notification
  channels card with none yet. Before, the only "Add channel" sat detached in
  the card header; after, the empty state carries it, the way the rest of the
  console's first-run empties already do.
