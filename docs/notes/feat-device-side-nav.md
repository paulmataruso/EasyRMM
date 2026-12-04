# feat/device-side-nav

## What changed (for the changelog)
- A device's sections (Overview, Hardware, Software, Patches, Logs and the rest) are now a vertical column between the
  main sidebar and the page, not a tab bar across the page. The column shows the device's name and online state at the
  top. It stays on every section of the device and is gone on other pages.
- Below the `lg` breakpoint the column is replaced by a "Section" picker at the top of the device page.

## How
- Active section was already in the URL (`?tab=`), so links, reload and Back work as before; `?tab=collected` still
  opens Event logs. No URL change, no redirect needed.
- `Layout.tsx` owns an empty slot element after the `<aside>` (outside `<main>`); `components/sideNavSlot.tsx`
  (`SideNav`) portals a page's content into it. The slot is zero width (`empty:hidden`) when nothing is rendered in it.
- `VerticalTabs` in `components/ui.tsx`: `role=tablist`, `aria-orientation=vertical`, `role=tab`, `aria-selected`,
  Up/Down/Home/End, same ids (`tab-<id>`) as before. Same list, order, hide rules as before; there are no badges and no
  clear groups in the existing order, so no group headings.
- A device without the EasyRMM agent has only Overview (as before), so it shows no column and no picker.
- The "online" text in the column is lowercase and a dot has the accessible name, so the existing `getByText("Online")` test still matches once.

## Proven where
- vitest `pages/devices/sideNav.test.tsx` (column present and outside main, hide rules, URL, keyboard, picker, gone
  without a device); all of `src/pages/devices` passes; `tsc --noEmit` clean.
- Before/after screenshots (light, dark, wide, narrow) from the README screenshot harness with demo data, in the
  session scratchpad `sidenav/`.
- Playwright e2e NOT run: the suite is one ordered story that needs a built server, agents and its own database on a
  shared machine. Checked by grep instead: `getByRole("tab", { name })` selectors (fix-queue, workspace-cmmc) match the
  column's tabs; no spec selects tabs by text or `#tab-` id.

## Other horizontal tabs for one selected object (not changed)
- Organization / site / group pages: `pages/organizations/levelTabs.tsx`, `GroupDetailPage.tsx`.
- Others: Patching, Reports, Settings, Quick Assist, Software catalog, Approvals, CMMC assessment (`<Tabs>` users).
