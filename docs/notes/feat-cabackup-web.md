# C3 feat/cabackup-web: the CA console (ADR-0103)

## Built
- `web/src/pages/devices/modules/roles/ca/BackupsSection.tsx`: a "Backups" view in the CA role (a segment beside Requests, Templates, Findings; `CaView.tsx` hunk).
  - `KeystoreNotice`, the policy card (schedule, key choice, retention, server bytes, overdue), "Back up now".
  - Backups table: taken, contents, size, checksum (title lists every part), password held in the keystore, last check. Same `TableWrap` and the one `RowMenu` (right-click, Shift+F10, row button): verify files, verify key, restore, download, show password, delete.
  - Policy dialog: the key choice has no default; typed CA name; step-up comes from the API client.
  - Download, show password and delete ask a reason. Where the two-person rule is on, a key-bearing backup shows the approval flow (ask, decide, use).
  - Restores list; a "restore onto a rebuilt server is not yet available" note with no button.
- `RestoreDialog.tsx`: states what changes (database back to the backup's time, revocations and issued certificates re-applied and never undone, CRL number never goes backwards, config and templates optional), the count of EasyRMM's own revocations from the preview, server refusals, typed computer and CA names.
- `backupTypes.ts`, `backups.test.tsx` (6 tests).

## Proven
tsc clean; vitest (roles folder, 112 tests) green; impeccable detect clean. Nothing run against a real server or CA.

## Decided in review
- The prompt says "restore needs the keystore open"; ADR-0103 and the C2 code say restore needs no keystore (M15b). Followed the code: restore is enabled with a sealed keystore. Key verify and show-password need it open (`canOpen`).
- The "live database cannot be read" acknowledgement is an always-visible unchecked box, because the server's preview cannot know it (the CA reports it later).

## Not done
- The firewall and SSH tabs and their shared components are not in this base, so the table, menu and dialogs follow the GPO and CA views. The integrator aligns them when the lines meet.
- No `npm run lint` script exists in this base; the impeccable detector was run instead.
- Restore progress (journal steps) is shown only as the restore's status and reason, not step by step.
- Rebuilt-server restore: wave 2 (C4).
