# ADR-0092: Private software installers

* Status: Accepted (2026-11-28). Implemented: upload of MSI, EXE, DEB and RPM
  packages as a private catalog source, and the agent's install job. Not run
  on a real computer.
* Builds on: ADR-0028 (software deployment), ADR-0073 and ADR-0081 (native
  handlers and params), ADR-0017 (jobs).

## Context
The software catalog of ADR-0028 drives public package managers only: winget,
Chocolatey, apt and dnf. An MSP also deploys installers that are in no public
repository: a customer's line-of-business `.msi`, an internal `.deb`, a vendor
`.exe`. Those went out as script jobs with hand-written download commands,
which cannot check a hash, cannot be a policy, and cannot be audited as
software.

## Decision
* **Private is one more source of the catalog.** `software_catalog.source`
  gains `private`, beside winget, choco, apt and dnf. There is no new table.
  The entry gains `file_path`, `file_size`, `sha256` and `installer_type`
  (`msi`, `exe`, `deb`, `rpm`), all set for a private entry and all empty for
  any other (a database check enforces both). Migration 00116.
* **Upload.** `POST /api/v1/software/packages` takes a multipart body: a
  `metadata` part (JSON: organization, name, program name, version, notes and
  an optional SHA-256) and then a `file` part. The file is streamed to disk
  and hashed as it arrives, never held in memory, and held to **500 MB**.
  The installer type comes from the file's extension and is checked against
  the file's first bytes (OLE header for `.msi`, `MZ` for `.exe`, `!<arch>` for
  `.deb`, the RPM lead for `.rpm`); a file that fails either check, or whose
  hash differs from the one the uploader gave, is refused and leaves nothing
  behind. A program name already in the organization's catalog is a conflict.
* **Storage.** Files live under the server's data directory,
  `<data>/packages/<organization>/<entry>/package.<type>`, which in the
  Docker deployment is `/srv/easyrmm/server/packages/` on the host. The
  name is built from ids, never from the uploaded name; files are mode 0600
  and their path is resolved inside the packages directory.
* **Use in policies.** A private entry is a catalog entry like any other: a
  policy installs, updates or removes it by scope. A policy reaches only the
  devices of the platform its installer runs on (`.msi` and `.exe` on Windows,
  `.deb` and `.rpm` on Linux). "Installed" is decided as for other sources, by
  the program name in the device's inventory, so the program name must be
  what the device lists. An `.exe` has no standard uninstall, so it can be
  installed and updated but not removed.
* **Deployment is a native job.** The job is a software job (so it keeps the
  Jobs list, retention, cancel, `device.software_action` audit and
  `software.manage` check) of shell `native` and handler `software.private`,
  with signed params: action, package id, name, version, installer type, size
  and SHA-256. The server checks, when the job is created, that the package
  exists, is the one the catalog records (size, hash, type) and belongs to
  each device's organization. Agents that do not list `job.native` and
  `job.params` do not receive it; it waits.
* **Download.** The agent downloads the file from
  `GET /api/agent/v1/software/packages/{id}`, an ordinary signed agent request
  (ADR-0009), so only an enrolled device of the package's organization is
  served and a disabled entry is not. The agent counts the bytes, compares the
  SHA-256 with the signed params, and installs nothing on a mismatch.
  People download through `GET /api/v1/software/packages/{id}/download`, which
  needs `software.manage`.
* **Installers.** `.msi`: `msiexec /i` (or `/x`) with `/qn /norestart`; exit
  codes 3010 and 1641 end successfully with a note. `.exe`: the file run with
  `/S`, so it must be an installer that takes that switch. `.deb`: `dpkg -i`
  (`-r` to remove) non-interactively, keeping changed configuration files.
  `.rpm`: `rpm -i` (`-U` to update, `-e` to remove). The agent runs them as it
  runs scripts, with the job's timeout, and reports the exit code and output.
* **Permissions.** Uploading and deleting need `software.manage` on the
  organization, like every catalog change. Only people with it see private
  entries.
* **Audit.** `software.package.upload` (name, program name, version, size,
  SHA-256, type) and `software.package.delete`, written in the same
  transaction as the change. Each deployment is the usual
  `device.software_action`, which also carries the hash.

## Consequences
* Every installer carries the hash of the exact bytes an operator uploaded;
  a tampered file on the server or in transit fails at the agent.
* Uploads live on the server's disk: back up `<data>/packages` with the
  database, or re-upload. A row whose file is missing or whose size changed is
  not served.
* Agents from before this ADR do not take the job. Linux agents now list
  `job.native` so that they can.
* Not decided here: code-signing checks of uploaded installers, per-device
  one-off installs outside a policy (a job can be created for a package from
  the API), and storage in an object store.
