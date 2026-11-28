# Updater 4b: the console's deployment page (ADR-0052)

## Built

- `server/internal/httpapi/updaterapi`: `GET /api/v1/updater/status` and `POST /api/v1/updater/request`, super
  administrators only. The status reads `status.json` and the `hold` file from `EASYRMM_UPDATER_STATUS_DIR`
  into its own mirror structs (the server does not import `updater/`), adds the server's version and
  `requestsEnabled`; with no `status.json` it answers `installed: false`. A request validates the action
  (`upgrade` or `rollback`) and the optional version, writes `<uuid>.json` (`id`, `action`, `version`, `by`) to the
  requests directory through a temporary `.tmp` file and a rename, audits `updater.<action>_requested` and answers 202
  with the id. An unset or missing directory answers 404 `updater_requests_unavailable`.
- Config: `UpdaterRequestsDir` (`EASYRMM_UPDATER_REQUESTS_DIR`, empty = off, absolute when set).
- Compose: the server mounts `${EASYRMM_DATA_ROOT}/updater/requests` at `/run/easyrmm-updater-requests`, read-write,
  and sets `EASYRMM_UPDATER_REQUESTS_DIR` to it. `TestComposeUpdaterStatus` allows that one mount, the server's only.
- Console: Settings → Deployment (`DeploymentTab`, super administrators only): version, updater state, attempt in
  progress or the last one, rollback window, needs-room and cut-short warnings, Upgrade (optional version) and Roll
  back dialogs. Polls every 5 s while an attempt runs or the server is held, else every 30 s. `UpgradeBanner` in the
  layout shows a slim bar for super administrators during an attempt or a hold. `fakeApi` base routes answer
  `GET /updater/status` (not installed).
- Coverage floor 80 for `updaterapi` in `scripts/ci/check-coverage.sh` (measured 84%).

## Tested

Go: status (not installed, valid file with every field, corrupt file), requests (upgrade, versioned upgrade,
rollback; file content, no leftovers, audit), refused bodies, unconfigured or missing directory, 403 for a
technician and 401 anonymous, config and compose tests. Console: page, both dialogs and their request bodies,
attempt in progress with banner and disabled actions, not installed, tab hidden from non-super-administrators.

## Needs a real computer

- The server container's user must be able to write to `<data root>/updater/requests` (setup.sh does not create it
  yet; the updater, not yet reading that directory, must create it with a mode the server's uid can write, and
  must read `<id>.json` only, ignoring `*.tmp`). The updater side of the request files is not built here.
- A real upgrade and rollback from the console, and the banner while the server is held (the banner can only show
  while the console is reachable; the hold makes the server answer only its health check, so it may never be seen
  mid-hold).
- The `by` field and the 5 s polling against a real status.json.
