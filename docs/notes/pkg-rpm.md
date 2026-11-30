# pkg-rpm: ADR-0056 slice 5, the RPM

No migration (90711 to 90719 unused).

## Changelog lines

- Added: the `easyrmm-agent` RPM for x86_64 and aarch64, built with `rpmbuild` (`scripts/release/build-rpm.sh`, `packaging/rpm/`) in a pinned container with networking off. It carries the agent byte for byte at `/usr/libexec/easyrmm-agent/easyrmm-agent` (link at `/usr/sbin`), makes `/etc/easyrmm-agent` (0700), runs `install --package rpm` in `%post` and `uninstall --package rpm` in `%preun`. `dnf remove easyrmm-agent` (or `yum`, `rpm -e`) removes the agent.
- Added: the server serves RPMs found in its agent directory at `/api/agent/v1/download/<file>` and lists them in `SHA256SUMS` and `GET /api/v1/agent-downloads` (`packages`).
- Added: Add devices shows the RPM install commands (enrollment file, then `dnf install`), with a note for edge builds' unsigned RPMs.

## Where signing hooks in (not built; key decision pending)

Released RPMs are signed with `rpmsign --addsign` on the finished files, from the same builder image, only in the protected `release` environment on `easyrmm-v*` tags. `build-rpm.sh` produces unsigned files; edge builds stay unsigned (the console says Fedora 45+ refuses them). The `.sha256` files and `SHA256SUMS` must be made after signing. The public key `RPM-GPG-KEY-easyrmm`, the console's import step and `rpm -K` in the release check come with the key.

## Not done (later slices / follow-ups)

- The server image does not yet include the RPMs: the Docker build, `release.yml` and the bundle must call `build-rpm.sh` against the release's agents and put the files in the agents directory (slice 3, one build).
- Whole-machine tests on Rocky 8/9, AlmaLinux 9 and Fedora 45 with systemd (the harness of ADR-0051). Verified here: build for both architectures, payload byte-identical, `rpm -i` and `rpm -e` on Rocky Linux 9 in a container without systemd (files unpacked, no agent installed, clean removal).
- rpmlint is not run; pinned-address (own CA) installs need the install script, since dnf does not trust that CA.
- Docs: agents guide, IMPLEMENTATION_STATUS and ROADMAP rows are for the integrator.
