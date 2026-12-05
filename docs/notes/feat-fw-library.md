# feat/fw-library (WP-L): the firewall rule library

## Built
- `server/internal/fwcatalog`: one Go list of 27 entries (ssh, http, https, http-alt, rdp, winrm-http/https, dns,
  dhcp-server, ntp, smb, ping, ldap, ldaps, kerberos, global-catalog, rpc, ca-enroll, dc, smtp, submission, imaps,
  pop3s, mssql, mysql, postgresql, syslog). `List`, `Get`, `ForPlatform`, `Expand(id, platform, ports)`.
  `Expand` turns the `dc` composite into its parts, drops rules for the other platform and repeats, and for `ssh`
  and `rdp` (`Resolve` = `ssh_ports` / `rdp_port`) uses the host's own ports when given, else 22 / 3389.
- `server/internal/httpapi/fwcatalogapi`: `GET /api/v1/firewall/library[?platform=linux|windows]`, signed-in session
  only. One `app.go` hunk (import and `Register`).
- `web/src/api/fwLibrary.ts`: types and `useFwLibrary(platform?)`.
- `scripts/ci/check-coverage.sh`: floor `fwcatalog 95` (measured 100.0; API package 100.0, no floor line added).
- No migration (static list), so prefix 99100 is unused.

## Proven
- Unit tests: every entry passes `linuxfw.Rule.Check` on all four backends and `firewall.Content.Normalize` on
  Windows; resolve, composite, platform-filter, broken-include and route-needs-session tests.
- Not proven on a real machine: nothing here reaches a computer.

## Decided in review
- `dc` composite = ldap, ldaps, kerberos, global-catalog, rpc, dns, smb (the plan only said "a DC composite").
- ICMP rules are carried as `icmp`/`icmpv6` with `icmpType: echo-request`; ping is v4 type 8 and v6 type 128.
- Windows keywords `RPC`/`RPCEPMap` live in the library as ports. Today's `PortsPattern` does not accept them: FW1
  must extend it when it adds keyword ports (plan §3.3). The library test skips the port pattern for those two.
- Linux ICMP is only checked structurally here, since `linuxfw.Rule` has no ICMP type until FW2.
- Firewalld service and ufw profile names are filled only where a standard one exists.

## Not done
- The "Add from library" UI (`LibraryPicker`) belongs to FW4a; `resolve` reads belong to FW1/FW2.
- Web gates: `tsc`/`eslint` could not run cleanly here (worktree has no installed modules; the shared copy is
  stale and fails on unrelated files). The new file has no type errors in that run.
