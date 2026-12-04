# feat/docs-assets-rest (P9: ADR-0066, 0063, 0062)

## Already built (verified in rc.14, not rebuilt)
- Credential and reference counts in organization and site delete confirmations (`docs.SiteCounts`, `OrganizationCounts`, commit cdcddb4b).
- Asset attachments in the documentation ZIP (`export.go` no longer skips `asset_id` rows; manifest subject is the asset).
- `internet_connection` assets on the Network tab (`ConnectionsCard` in `web/src/pages/network/NetworkPanel.tsx`, `ListConnections`, `SetConnection`).
- Job output downloads (ADR-0064: `?download=`, `output.zip`).
- ADR-0062 guide *Snapshots* text (`docs/operations/backup-restore.md`, `--resumes-after`).
- The keystore browser spec (`web/e2e-keystore/keystore.spec.ts`) exists; its prlimit CI-step check needs a real run and stays on the proof checklist (P8's area).

## Built
- A download of a run's output (`?download=stdout|stderr|json`) and a job's `output.zip` now need a stepped-up session: `401 step_up_required` before anything is read or recorded. Reading output on the page is unchanged. Decided in review; ADR-0063 amended.
- Console: new `DownloadButton` (fetches through the step-up-aware `download()`, then saves). Run page, job page and device script runs use it instead of links.
- Operations guide (`scripts-and-jobs.md`) says downloads ask for the second factor.
- `web/e2e/docs-tabs.spec.ts`: Documentation, Credentials (reference dialog) and Files tabs on a new site, and the site-delete confirmation counts.

## Proven where
- Go integration tests against a real PostgreSQL: `TestJobDownloadsAPI` (refused before step-up, every caller steps up, audit rows) and `TestJobOutputZipLimit`; `TestHTTPStepUp` still passes.
- vitest: `jobs.test.tsx` (buttons, a step-up before the file is saved), `deviceRuns.test.tsx`.
- Playwright: `console.spec.ts` first two tests plus `docs-tabs.spec.ts`, 4 passed on a throwaway server. No real computer involved.

## Not done
- Credential counts in the browser delete dialog: the e2e server runs no keystore, so credentials cannot be made there (integration tests cover the count).
- Keystore host spec: exists, not changed; the prlimit CI step check needs the host.
