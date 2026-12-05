# fix/admx-nav: ADMX browsing crash, and navigation like the device column

## Cause of the crash

The server answers the settings list for a category that has no settings in the chosen scope as `{"total":0,"items":null}`.
`ListPolicies` built its rows with `var rows []PolicyRow`, and Go writes a nil slice as `null`. The category tree counts
Computer and User settings together, so a category that holds only user settings (for example Control Panel > Display,
Add or Remove Programs, Printers, Programs) is listed in the tree. Choosing it while Configuration is Computer returns
`items: null`, and `TemplatesPanel` read `page.items.length`, which throws. Nothing caught it, so the console's error
boundary replaced the page. Seen on the real DHI domain controller (438 template files, 423 categories): 6 categories
answer `null`, among them `Microsoft.Policies.ControlPanelDisplay:Display`.

All 1080 real settings were also read and checked (every element type, null fields, `$(string.x)` leftovers, enum items):
none of them breaks the editor. Category cycles and missing parents do not crash the old code but were mis-drawn.

## Fix

- Server: lists and the category tree are `[]` on the wire, never `null`; the tree skips a category that does not exist.
  Test: `admx_actions_test.go`.
- Console: `policyItems` and `categoryItems` (admx.ts) read the answers as they come: a null or missing list is empty,
  junk entries are dropped, a category with no name or an unresolved `$(string.x)` shows its ID with a "no name" note,
  a category whose parent is not loaded stands at the top with a note in its tooltip. The setting editor shows the ID when
  the name is missing, names a nameless choice "Choice n", and ignores a missing choice list or explanation.

## Navigation like a device's section column

New `components/TreeNav.tsx`, used by the ADMX browser in place of the old button list:

- Same rows as `VerticalTabs`: same classes, active colour, truncation, header (`Categories`) and border.
- Keys: Up, Down, Home, End move; Right opens a branch (or steps into it), Left closes it (or steps to the parent);
  Enter or Space chooses. One tab stop (roving), `role="tree"` with `aria-level`, `aria-expanded`, `aria-selected`.
- Branches collapse and open; the path to a chosen category is opened. Orphans and cycle members are shown, never lost.
- Resizing: a handle on the right edge (drag, arrows, Home/End, Enter or double click to reset), width kept in the browser.
  Default width is the device column's (13rem). It never takes more than 45% of the space it is in, so the resizable main
  sidebar (rc.18) cannot squeeze the settings list out. Below the `lg` breakpoint it stacks above the list.
- The ADMX tree has no right-click menu today, so none was added; the registry tree's menu is unchanged.
- It does not use the page-level side column slot, because that slot is already the device's sections.

## Tested

- Reproduced first: a test serves `{"total":0,"items":null}` for a user-only category and chooses it (the page went blank).
- Real data (`admxReal.fixture.json`, read from the test DC): the whole 423-category tree is kept with nothing lost or
  doubled; every kind of real setting (15 samples, one of each element mix, one with no path) opens in the editor.
- Odd data: cycle, self parent, repeated id, nameless and unresolved names, null tree, unknown element type, null choices.
- Keys, active-row classes, resizing, persisted width and reset.
- Full web suite: 1802 tests pass; `tsc --noEmit` clean; impeccable detect clean; `go test` for grouppolicy passes.

## Only a real browser can confirm

- Pointer drag of the handle (jsdom has no pointer capture), and how the 45% cap looks at narrow widths with the main
  sidebar dragged wide.
- That the new look matches the device column on screen (same classes, but not compared pixel by pixel).
- The crash fix against the owner's host (not touched; needs a release).

## Added: shared right-click menu and refinement

- `TreeNav` uses the console's shared `RowMenu` (right-click, a "..." button on each row, Shift+F10 / the context-menu key):
  Open, Expand/Collapse, Expand all below, Collapse all, Copy category path. A setting row in the list has the same
  menu with Edit setting and Copy category path.
- Refinement kept inside the design tokens: a filter box that stays at the top while the tree scrolls (matches marked,
  parents shown and opened), skeleton while loading, empty and no-match states, tabular counts, reduced motion respected.
  Not done: indent guides and category icons (flat, no decoration per DESIGN.md), scope switch stays in the toolbar.
- No before/after screenshots: no browser rendering was available here.
