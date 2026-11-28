# ADR-0056 slices 3 and 4: one build, and the DEB

Notes for the integrator and the CHANGELOG. No migration.

## Slice 3: one build

* `scripts/release/agents.sh` is the one recipe for the agents. `make
  build-agents` now calls it (it used its own flags, so its bytes differed
  from a release's: no `-buildvcs=false`).
* The release files (`bundle.sh`), the server image (`docker/server/Dockerfile`)
  and the DEBs all take those bytes. `check-agents.sh` compares the image's
  agents with the release's, and now also runs `check-debs.sh` on the DEBs the
  image carries; `bundle.sh` runs it on the release's own.
* A build of the image from source still compiles its agents, as the ADR says.

## Slice 4: DEB

* `scripts/release/deb.sh <version> <agents-dir> <out-dir>` builds
  `easyrmm-agent_<version>_{amd64,arm64}.deb` with `dpkg-deb` (xz,
  `--root-owner-group`, dates clamped to `SOURCE_DATE_EPOCH`), from
  `scripts/release/deb/` (`control.in`, `postinst`, `prerm`, `postrm`).
  Versions: `1.2.3`, `1.2.3~rc.1`, `1.2.3+4.gabc`, `0.0.0~dev`.
* Layout as the ADR: the copy in `/usr/libexec/easyrmm-agent/`, a link in
  `/usr/sbin/`, an empty `/etc/easyrmm-agent/` (0700), the licence. `postinst
  configure` runs `install --package deb`; `prerm remove` runs `uninstall
  --package deb`; a purge removes `/etc/easyrmm-agent`. Every script exits 0.
* `check-debs.sh` checks the agent inside each DEB is the release's, byte for
  byte, and the files, modes, scripts and fields.
* The server (`agents.Builds`) loads DEBs from the agents directory as
  *packages*, not builds (nothing updates to them): they are served at
  `/api/agent/v1/download/<file>`, listed in `SHA256SUMS` and in
  `/api/v1/agent-downloads` as `packages`. The image's Dockerfile builds them
  (needs `apk add dpkg` in the agents stage); `.dockerignore` now lets
  `LICENSE.md` through.
* **Add devices** shows the DEB steps on Linux, with the token read at a
  prompt, for addresses without the server's own certificate authority (the
  agent has no CA input for a package; those addresses keep the install command).
* Tried in a `debian:12-slim` container: install (no systemd: it says so and
  installs no agent), remove, purge.

## Not done

* The reusable workflow for pull requests and `main` builds, and the
  Debian/Ubuntu machine tests, arm64 container test and bundle test (ADR
  slice 4's verification): only the container test above and the unit test
  `TestBuildsPackages` ran. The web test (`debInstallCommand`) was written but
  not run here (no `node_modules`).
* The agent has no way to take the server's own CA through a package; the
  console says to use the install command for such addresses.
