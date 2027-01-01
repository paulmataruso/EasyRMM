# Console layout second pass — visual passes 2 & 3 (taste / anti-slop)

Before/after for the taste and anti-slop lenses applied to the console. Both
lenses found the console already restrained and in-system (no glows, gradient
ornament, gradient text, neon or off-brand accent; single-colour icons; blue
accent held), so the only change worth making was one coherence fix.

Generated from the console's production build with fictional demo data by
`web/screenshots/taste-visual.spec.ts`:

```
cd web && npm run build
EASYRMM_TASTE_OUT=<dir> npx playwright test -c playwright.screenshots.config.ts taste-visual
```

- `defender-exclusions-before.png` / `defender-exclusions-after.png` — the
  Microsoft Defender exclusions card. The per-row status marks were bare text
  glyphs (`✓ / ✗ / –`), all in one neutral colour; they now use the console's
  own line-icon set in its semantic colours — a green check, a red cross and a
  muted dash — so working, broken and not-needed exclusions read at a glance,
  the way status reads everywhere else in the console. The screen-reader labels
  are unchanged.
