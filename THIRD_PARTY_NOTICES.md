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
| guacd (Apache Guacamole server) | Speaks RDP for the Hyper-V console and RDP through a host (ADR-0104); container image `guacamole/guacd:1.6.0`, unmodified, started with its own command, on its own internal network; pinned by digest in `deploy/docker-compose.yml` | Apache-2.0; bundles FreeRDP (Apache-2.0) and other libraries under their own licences | https://github.com/apache/guacamole-server |
| Wireshark (`sharkd`) | Dissects the packets of a capture for the packet viewer (ADR-0110): the Debian package `wireshark-common`, unmodified, run by its own command in the `pcapview` container (no network, read-only root), which the server talks to over a Unix socket in JSON; nothing of it is linked into or copied into EasyRMM. Its source is Debian's: `apt-get source wireshark` (the version is in the image's `dpkg -l`), and upstream at https://gitlab.com/wireshark/wireshark. The base image is `debian:bookworm-slim`, pinned by digest in `docker/pcapview/Dockerfile` | GPL-2.0-or-later (Wireshark); Debian's own licences for the rest of the image | https://www.wireshark.org |

MeshCentral and MeshAgent are trademarks of their respective owners. EasyRMM
is not affiliated with or endorsed by the MeshCentral project.

## Data files

| Component | Use | Licence | Source |
|---|---|---|---|
| EFF Large Wordlist for Passphrases (`server/internal/keystore/wordlist/eff_large_wordlist.txt`, the 7,776 words without their dice numbers) | The generated six-word passphrase that protects the keystore's key (ADR-0081) | CC BY 3.0 US, (c) Electronic Frontier Foundation | https://www.eff.org/deeplinks/2016/07/new-wordlists-random-passphrases |
| WinUtil data files (`server/internal/winutil/upstream/`: `tweaks.json`, `feature.json`, `applications.json`, `appx.json`, `dns.json`, `preset.json`, vendored at the release named in `UPSTREAM.json`, with upstream's `LICENSE`) | The tweaks, toggles, features, application list and DNS providers the WinUtil tab offers (ADR-0109); the data is read and run by EasyRMM's own runner, upstream's program is not included | MIT, (c) 2022 CT Tech Group LLC | https://github.com/ChrisTitusTech/winutil |

## Console packages

The console's Markdown rendering (documentation pages, ADR-0066) uses these,
pinned in `web/package-lock.json`. The packages they bring are in the
inventory CI attaches to each release.

| Package | Use | Licence | Source |
|---|---|---|---|
| react-markdown 10.1.0 | Shows a page's Markdown as React elements, with no HTML passed through | MIT | https://github.com/remarkjs/react-markdown |
| remark-gfm 4.0.1 | GitHub's tables, task lists, strikethrough and autolinks | MIT | https://github.com/remarkjs/remark-gfm |
| guacamole-common-js | Shows a Hyper-V console or an RDP session in the browser (ADR-0104); the official Apache Guacamole 1.6.0 release (`org.apache.guacamole:guacamole-common-js:1.6.0`), vendored unmodified in `web/vendor/guacamole-common-js/` with its LICENSE and NOTICE; its signature was checked against Apache's KEYS and its checksums are in `SOURCE.txt` and `SHA512SUMS` there, so each upgrade is checked the same way | Apache-2.0 | https://guacamole.apache.org/ (source: https://github.com/apache/guacamole-client) |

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
| golang.org/x/crypto, golang.org/x/net, golang.org/x/time, golang.org/x/sync, golang.org/x/text, golang.org/x/image | BSD-3-Clause |

Frontend packages are listed in the generated inventory once the web
application is built.

## Test fixtures

The JSON files in `agent/hardware/testdata/redfish/` are copied from the DMTF Redfish mockup `public-rackmount1` in
https://github.com/DMTF/Redfish-Publications (folder `mockups/`). They are used only by tests and are not shipped in any build.
Their licence:

    BSD 3-Clause License
    
    Copyright (c) 2014-2025, Contributing Member(s) of Distributed Management Task
    Force, Inc.. All rights reserved.
    
    Redistribution and use in source and binary forms, with or without modification,
    are permitted provided that the following conditions are met:
    
    1. Redistributions of source code must retain the above copyright notice, this
    list of conditions and the following disclaimer.
    
    2. Redistributions in binary form must reproduce the above copyright notice,
    this list of conditions and the following disclaimer in the documentation and/or
    other materials provided with the distribution.
    
    3. Neither the name of the copyright holder nor the names of its contributors
    may be used to endorse or promote products derived from this software without
    specific prior written permission.
    
    THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
    ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
    WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
    DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
    ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
    (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
    LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
    ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
    (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
    SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
