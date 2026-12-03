# feat/script-ui-tests

Based on `feat/script-library`.

## Changelog

- Scripts page: a "Favourites only" filter next to Source, Category and Platform. It is kept in the address
  (`?favorite=true`) and uses the server's existing `favorite=true` query.
- `scripts/e2e/start-server.sh` now sets `LOGIN` on the `easyrmm_owner` and `easyrmm_app` roles every run, so it works
  when the roles already exist as NOLOGIN.

## Proven

- Unit tests (`web/src/pages/scripts/favorites.test.tsx`): the filter, the address, the empty state, opening from a link.
- Browser tests (Playwright, under the e2e lock, fresh server each run):
  - `web/e2e/scripts-ui.spec.ts`: star, unstar and reload; Favourites only; "Run script" in a device's right-click menu
    lists only starred scripts, and the run opens a card with only that run's output; the empty-favourites menu entry;
    the per-device runs list on the Scripts page.
  - `web/e2e/left-behind.spec.ts`: the removed-devices banner, "Remote access was removed" and "Dismiss" per device and
    "... from all" / "Dismiss all", with audit records.
  - `web/e2e/scripts-builtin.spec.ts`: a built-in row shows its category and badge; the copy made by Duplicate is listed
    under Yours and not under Built-in.
  - `web/e2e/enroll.ts`: shared helper that enrolls stand-in devices.

## Not done / caveats

- No MeshCentral runs in the e2e suite, so the left-behind mark (`retired_devices.mesh_may_remain`) is set with `psql`
  after the device is removed. Everything else in that spec is the product's own flow.
- Focus returning to the tree row when the output card closes is covered by the unit test only; in the browser the row
  did not hold focus after Close (not investigated).
