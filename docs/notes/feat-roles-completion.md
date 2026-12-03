# feat/roles-completion: the completion pass for the Windows server-role modules (ADR-0076)

## For the changelog
- DNS Server tab: set the forwarders, turn scavenging on or off, and choose who may copy a zone and who is told of a change (transfers to any server are never offered).
- DHCP Server tab: shows failover relationships, read only.
- File shares tab: per share, Folder (read the NTFS entries, add or remove an entry, with a count of what Windows must rewrite and a tick for a large folder, behind a second factor) and Quota (FSRM: set, change, remove).
- Print server tab: set a printer's default sides, paper size and colour; rename a printer.
- Certificate authority check: ESC5 (permissions on the directory objects the CA relies on).

## What was proven where
- Go: catalog, tiers, pins, guards (protected paths, lock-out, weakening, typed values, hostile values), result decoding for every new action; `go test ./internal/winmod/...` passes. The PowerShell logic test for ESC5's rights check runs only where PowerShell exists (CI).
- Web: vitest for each new dialog (request body, confirmation text, large tree, reader without manage).
- Real domain controller (ad-certserver, read only, 2026-12-03): `dns.status` with the new fields ran and its output is the `dns.status` fixture; `quota_list` answers `module_missing` (FSRM is not installed there); `ntfs_acl_get` answers `protected_path` for the only share (CertEnroll, under the Windows folder); the ACL reading code (`Convert-AceRow`, `Test-KeepsCoreAccess`, `Measure-Tree`) ran on that folder and its output is the `ntfs_acl_get` and `ntfs_preview` fixtures (path and share renamed); the ESC5 rights test classified the real ACLs of all seven PKI objects as read-only for Authenticated Users and Everyone (no finding). That last check bound with explicit credentials, because a WinRM network logon cannot bind LDAP without them (the agent runs as SYSTEM). `ca_findings` as a whole could not run in that session for the same reason (it already failed there in the template search before this change).
- Only in tests, never run: every change path (forwarders, scavenging, transfer, NTFS edits, quotas, printer defaults and rename). The DC's DHCP, FSRM and Print Server roles are not installed, so `failover_list`, the quota reads and the print scripts were not run on a real machine; the failover output shape is written from documentation.
- The AST and command-parameter checks (`scripts/ci/check-winmod-ast.ps1`) need PowerShell and were not run here; CI runs them.

## Not done
- DNS: replication scope, cache clear, reload, service restart; DHCP: create, break, replicate failover and service restart; `dns_zone_deleted`, `dns_forwarders_changed`, `share_changed`, `fsrm_quota_high`, `ca_certificate_revoked` alerts; PrintService event alerts; the CA's CDP fetch.
- NTFS: one edit at a time per device is not enforced; the old SDDL is in the run result, not the audit row; FSRM templates.
- ESC5 does not check the CA's computer account.
- The ADR's "last preview within 10 minutes" memory on the server: replaced by the script's own count at the time of the edit.
