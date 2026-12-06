# Third-party image pins (chore/thirdparty-image-pins)

Trivy: `--scanners vuln --severity HIGH,CRITICAL --ignore-unfixed`. Counts are fixable findings.

| Image | Before | After | Findings before | Findings after |
|---|---|---|---|---|
| postgres | `18.6-alpine3.24@sha256:9ba53c7d41ea` | `18.7-alpine3.24@sha256:0115267ab5a5` | 59 | 40 |
| meshcentral | `1.3.1@sha256:266b01942545` | `1.3.2@sha256:a2eb6d93a415` | 150 | 38 |
| authentik server | `2026.8.5@sha256:602227a86455` | `2026.8.7@sha256:1675a017c46b` | 164 | 9 |

## What changed
- Pins in `deploy/docker-compose.yml` (the one source the release manifest and `setup.sh --upgrade` read), the
  Makefile, `docs/architecture/edge-manifest.md`, the EasyPatch test Postgres image and the MeshCentral rename test.
  An upgrade pulls the new pins from the release's compose file; nothing else changes on the host.
- Why Dependabot missed them: `.github/dependabot.yml` listed no `/deploy` directory, and the docker ecosystem reads
  compose files only from listed directories. Added `/deploy`; Postgres major and Authentik minor/major bumps are
  ignored (a Postgres major needs a dump and restore; a new Authentik calendar minor, such as 2026.11.0, is a
  deliberate upgrade).

## Choices
- Postgres: 18.7 on the same alpine 3.24. Same major, no dump or restore.
- MeshCentral 1.3.2 (patch): XSS escapes, Duo and MySQL fixes, a Node version warning. No config or db migration noted.
- Authentik 2026.8.7 (patch of the same line). 2026.11.0 was released 2026-12-03 and was not taken.

## Remaining findings
- postgres (40): Go `stdlib` 26 (the `gosu` helper binary, only used at container start), libxml2 7, openssl 4, busybox 2.
- meshcentral (38): `tar` 19, `undici`, `brace-expansion` (Node dependencies bundled by MeshCentral), mariadb 4
  (client package, unused with Postgres), openssl 4.
- authentik (9): Debian openssl packages and `setuptools`; fixed upstream only with a new base image.

## Proven / not done
Not proven on a real host. CI runs: see the final report.
