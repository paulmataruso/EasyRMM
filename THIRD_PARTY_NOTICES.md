# Third-party notices

EasyRMM is licensed under FSL-1.1-ALv2 (see `LICENSE.md`). It includes or
runs alongside the following third-party software, each under its own licence.
This file is shipped with every server image and endpoint package. A complete,
machine-generated inventory of library dependencies is produced by CI
(`licenses` job) and attached to each release.

## Components distributed with EasyRMM

| Component | Use | Licence | Source |
|---|---|---|---|
| MeshCentral | Remote access server (container image, unmodified) | Apache-2.0 | https://github.com/Ylianst/MeshCentral |
| MeshAgent | Remote access agent bundled in endpoint packages (unmodified binary) | Apache-2.0; bundles OpenSSL, libjpeg-turbo, Duktape and zlib under their own licences | https://github.com/Ylianst/MeshAgent |
| PostgreSQL | Database (container image) | PostgreSQL Licence | https://www.postgresql.org |

MeshCentral and MeshAgent are trademarks of their respective owners. EasyRMM
is not affiliated with or endorsed by the MeshCentral project.

## Data files

| Component | Use | Licence | Source |
|---|---|---|---|
| EFF Large Wordlist for Passphrases (`server/internal/keystore/wordlist/eff_large_wordlist.txt`, the 7,776 words without their dice numbers) | The generated six-word passphrase that protects the keystore's key (ADR-0081) | CC BY 3.0 US, (c) Electronic Frontier Foundation | https://www.eff.org/deeplinks/2016/07/new-wordlists-random-passphrases |

## Console packages

The console's Markdown rendering (documentation pages, ADR-0066) uses these,
pinned in `web/package-lock.json`. The packages they bring are in the
inventory CI attaches to each release.

| Package | Use | Licence | Source |
|---|---|---|---|
| react-markdown 10.1.0 | Shows a page's Markdown as React elements, with no HTML passed through | MIT | https://github.com/remarkjs/react-markdown |
| remark-gfm 4.0.1 | GitHub's tables, task lists, strikethrough and autolinks | MIT | https://github.com/remarkjs/remark-gfm |

## Development tooling vendored in the repository

| Component | Use | Licence | Source |
|---|---|---|---|
| Impeccable skill files (`.claude/skills/impeccable/`, `.claude/agents/impeccable-*`) | Design workflow for contributors using Claude Code; not shipped in any build | Apache-2.0 | https://github.com/pbakaus/impeccable |

## Go modules (server and agent)

| Module | Licence |
|---|---|
| github.com/jackc/pgx/v5 | MIT |
| github.com/pressly/goose/v3 | MIT |
| github.com/google/uuid | BSD-3-Clause |
| github.com/pquerna/otp | Apache-2.0 |
| github.com/coder/websocket | ISC |
| github.com/boombuler/barcode | MIT |
| github.com/caddyserver/certmagic, github.com/caddyserver/zerossl, github.com/mholt/acmez/v3 | Apache-2.0 |
| github.com/libdns/libdns, github.com/miekg/dns, go.uber.org/zap | MIT, BSD-3-Clause, MIT |
| golang.org/x/crypto, golang.org/x/net, golang.org/x/time, golang.org/x/sync, golang.org/x/text | BSD-3-Clause |

Frontend packages are listed in the generated inventory once the web
application is built.
