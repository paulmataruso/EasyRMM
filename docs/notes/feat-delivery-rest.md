# feat/delivery-rest (P7)

Base: `origin/release/1.0.0-rc.14`. No migration was needed (the `970xx_` range is unused).

## Left out on purpose
* **The operator's signed MSI script and guide (ADR-0056 slice 7):** code signing is on hold, so it was not built.

## Already built (checked in the code, so not rebuilt)
* **Quick Assist runner SHA-256 on the link page:** the page lists the hash and size of the base program for each OS and
  architecture, with a verify command. Added a Windows PowerShell command beside the `head | sha256sum` one.
* **Arm runner and `run.sh`:** the page lists Windows and Linux arm64; `run.sh` maps `aarch64`/`arm64`. Added tests
  (`arm64_test.go`). Not run on a real Windows on Arm computer.
* **The agent reports `replayed` in the heartbeat:** `ChannelReport.LastReplayed`, set by `agent/channel`, read in
  `agentapi`. ADR-0059's "not built" line was stale and is fixed.
* **Ring coverage for WebSocket frames and Quick Assist tickets:** both already follow the ring (`channelKey`,
  `UseRing`). Added `TestChannelFramesFollowTheRing`; the Quick Assist one existed. ADR-0057's "not yet through the
  ring" is fixed.

## Built
* **`setup.sh --upgrade` refuses a jump over a stop (ADR-0052).** The bundle carries `deploy/upgrade-from`
  (`deploy-tree.sh`); `deploy/scripts/upgrade-stop.sh` compares it with the running version (the updater's word in
  `EASYRMM_UPGRADE_FROM`, else the running server, else the old `.env`; no version means refuse). The updater passes the
  version it read (`runSetup`). Bug found and fixed: `bundle.sh` took the first line of `scripts/release/upgrade-from`
  after stripping comments, which was empty, so no manifest named the stop; it now takes the first non-empty line.
* **ADR-0053:** a webhook's 413 splits its delivery in two, once (alerts, or the alerts folded into an outage); a
  policy change's hold lasts until `PolicyHold` after the serving floor, so it outlasts a restart; planner
  transient-failure tests with the failure injected by a trigger.
* **Bulk device removal (ADR-0050):** `POST /api/v1/devices/bulk-removal` (step-up, 200 devices at most, each device on
  its own, one `device.bulk_removal` audit record); a *Remove N devices…* button and dialog on the device list (typed
  `remove N`, optional "without waiting").

## Proven where
* Tests only, on a local PostgreSQL: `TestBulkDeviceRemovalAPI`, `TestChannelFramesFollowTheRing`, the notify tests
  (`split_*`, `hold_restart_*`, `planner_transient_*`); `upgrade-stop_test.sh` (no root, no Docker); the updater's
  `TestRunSetupPassesTheRunningVersion`; vitest `bulkRemoval.test.tsx`.
* Not proven on a real computer or a real upgrade: `setup.sh --upgrade` was not run against a real deployment; the
  Docker `exec` path for the running version is not covered by the script test (a missing Docker gives the `.env` path).

## Not done
* Operator's signed MSI (above).
* Webhooks queue one alert per event, so the 413 split reaches only a site outage's folded alerts today.
* A release's workflow check that `release.yml` refuses a tag above the stop on a commit without it (ADR-0052 "Release
  order") was not checked or changed.
* No Playwright spec for bulk removal (vitest only).
