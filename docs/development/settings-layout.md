# Settings layout

Every Settings page (`web/src/pages/settings/`) is built from the same few parts, so a page looks the same wherever it is.

## Page structure

1. `PageHeader` (breadcrumb "Settings", the page's name, one sentence). `SettingsPage` draws it; a tab does not.
2. One body, one of:
   - `SettingsGrid`: two equal columns from the `xl` breakpoint (1280px) up, one below. Cards in a row are the same height.
     Anything that must run the full width (a table, an alert, a long form) goes in `SettingsWide`.
   - `SettingsSplit main side`: two thirds and one third. Only where one part clearly leads (the mail server form, the patching
     engine) and the other is its limits or status.
   - `SettingsStack`: full-width cards one under the other. For tables and pages made of one long list.
3. The page body is never wider than the shell's 1440px; it never scrolls sideways.

## Spacing

One scale: 20px (`gap-5`) between cards, rows and the header; 16px (`p-4`) inside a card; `space-y-3` or `gap-3` between fields. A
page does not set its own gap.

## Grouping

- One card, one topic. The card's title says it.
- Put a status and what to do about it in one card; put a setting and its limits in one card.
- A card with a form ends with its Save button on the right, under a rule.
- Alerts that apply to the whole page come first, in `SettingsWide`.

## What moves where

| Page | Body |
| --- | --- |
| Remote access | Grid: MeshCentral, How it works |
| Agent updates | Grid: Rollout, Agents; Wide: Signed Windows builds |
| Updates | Wide: alerts and the running attempt; Grid: Releases, This deployment; Watchdog (and Roll back beside it when one is possible) |
| General | Grid of its five cards |
| Log settings | Grid: Disk, Platform; Wide: Organizations |
| Names | Grid of the steps; Wide: History |
| Agent settings | Panel, then a Grid of the two device lists |
| Notifications, Patching engine | Split |
| Certificates, Keystore, Patching, Job key, Single sign-on, Syslog destinations, Users, Audit log, Agent files | Stack |

`web/screenshots/settings-layout.spec.ts` checks the grid pages at 1440 x 900: cards of a row share a top and a height, the gap is 20px,
and nothing scrolls sideways.
