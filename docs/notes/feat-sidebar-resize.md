# feat/sidebar-resize

## For the changelog
- The main sidebar can be resized on large screens (`lg` and up). Drag its right edge, or focus the handle and use the
  arrow keys (16 px steps), Home (icon rail) and End (widest). Double-click or Enter resets to the automatic width.
- Narrow enough, the sidebar becomes an icon rail on every page: labels and the section tree hide, each icon keeps its
  name as tooltip and `aria-label`, counters stay as small badges, the account and Sign out buttons stay. The main menu
  is fully usable in the rail.
- Above the rail the width is kept between 240 and 480 px (and at most half the window). The chosen width is kept in
  the browser (`localStorage` key `easyrmm.sidebar.width`) and wins over a tree's automatic width until reset.
- The mobile drawer is unchanged.
- RSoP (`group_policy.rsop_read`), user scope: GPOs that were filtered out (Not Applied, Empty) showed their GUID as the
  name. The script now reads the display name from the policy object in the computer's own domain
  (`CN={guid},CN=Policies,CN=System`) and keeps the GUID if that read fails.

## Files
- `web/src/nav/resize.ts` (width logic, storage, keys), `web/src/components/SidebarResizer.tsx`, `Layout.tsx`.
- `server/internal/winmod/grouppolicy/src/rsop_read.body`, regenerated `scripts/rsop_read.ps1` and its pin in `pins.go`
  (only `rsop_read` changed).

## Proven where
- vitest: `resize.test.ts` (clamp, rail threshold, persist, reset, keys) and `SidebarResizer.test.tsx` (ARIA, keys,
  double click, Enter); the whole web suite passes (1762 tests). `tsc --noEmit` clean; impeccable detect clean.
- Go: `go vet` and `go test` for `winmod/grouppolicy` pass; the new test checks a real gpresult user-scope sample
  (`testdata/sample/rsop_filtered_user.xml`, from the Win11 VM) and that the script resolves GUID names.
- VM read: gpresult on `easyrmm-test-win11` confirmed both filtered GPOs have their GUID in `Name` and the domain in
  `Path/Domain`, with no other node holding the name.

## Not done
- Playwright spec `web/e2e/sidebar-resize.spec.ts` is written and type-checks but was NOT run: it needs the built server,
  the e2e database and the console.spec story. Selectors (the devices tree name) may need a tweak on first run.
- The LDAP name read was not run as SYSTEM (the VM check ran as a local account, which cannot bind to the domain, and
  registering a task to run as SYSTEM was refused). The script runs as SYSTEM in production, where the machine
  account can read policy objects. If the read fails the GUID is shown as before.
- No real-browser look at the rail (no dev server run).
