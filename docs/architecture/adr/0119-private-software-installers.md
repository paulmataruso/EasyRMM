# ADR-0119: Private software installers, completed

* Status: Accepted (2026-12-22). Implemented in the same change.
* Extends: ADR-0092 (private software installers), which this does not replace.
* Builds on: ADR-0028 (software deployment), ADR-0049 (Authenticode reader),
  ADR-0009 (signed agent requests), ADR-0017 (jobs).

## Context
ADR-0092 already lets an operator upload an `.msi`, `.exe`, `.deb` or `.rpm`
into an organization's software catalog, install it by policy, and have the
agent check its SHA-256. What it lacks in daily use:

* no MSIX;
* an `.exe` is always run with `/S`, and cannot be removed;
* "installed?" is only the program name in the inventory;
* nothing shows who signed an installer;
* there is no way in the console to put one package on chosen devices, a site
  or a group, or to see where it went;
* the same file uploaded twice is stored twice, and deleting a package takes
  the policies that use it with it;
* a broken download of a large file starts again from nothing.

## Decision

### One library, per organization
The library stays the `private` source of the software catalog, owned by one
organization. There are **no platform-wide items**: a file one tenant's
operator can see and another's devices run is a cross-tenant path, and the
same file uploaded in two organizations is stored once anyway (below).

### Types
`.msi`, `.msix` (new), `.exe` on Windows; `.deb`, `.rpm` on Linux. There is no
macOS `.pkg`: the EasyRMM agent has no macOS build, so there is no device to
run it on. `.msixbundle` is not taken.

The limit stays **500 MB**. The type comes from the extension and is checked
against the first bytes; an `.msix` must also be a zip that holds
`AppxManifest.xml`.

### What an item records
Version and notes as before, and:

* **Arguments** (`.msi` and `.exe`): extra text put on the installer's command
  line exactly as written. An `.exe` with none gets `/S`; an `.msi` always
  gets `/qn /norestart` and the arguments after them. No shell reads them:
  the agent starts the program itself. They are not secrets: they are in the
  signed job and the audit log, with values of names like `KEY`, `PASSWORD`
  or `TOKEN` masked in the audit log.
* **Uninstall command** (`.exe` only, optional): the full path of a program on
  the device with its arguments. Without it an `.exe` cannot be removed.
* **Detection rule**: how to tell it is installed.
  * *program* (default): the program name in the device's inventory, decided
    on the server as before.
  * *file*: an absolute path that exists on the device.
  * *registry* (Windows): a key under `HKLM\` that exists.
  * An `.msix` is always detected by its package identity name, read from its
    manifest, which is also its program name (the inventory does not list
    MSIX apps).

  A file, registry or MSIX rule is evaluated by the agent in the job: before
  running (already in the wanted state: succeed without running) and after
  (the installer succeeded but the rule disagrees: failed). The server cannot
  know these, so a policy with such a package creates the job and the device
  answers, as winget installs already do.

### Signer
At upload the server reads the Authenticode signature of a Windows installer
and records the signer's name and one of:

| State | Meaning |
|---|---|
| `signed` | `.exe`: the signature covers these bytes and the signer's certificate made it |
| `signer_read` | `.msi`, `.msix`: the signer's certificate is named in the file; that it covers the file is **not** checked here (Windows checks it on the device) |
| `unsigned` | no signature |
| `invalid` | an `.exe` whose signature does not cover it |
| `unknown` | it could not be read |

The certificate chain and revocation are not checked by the server (ADR-0049);
the console says who the certificate names, never that it is trusted. Nothing
is refused for being unsigned.

### Storage: by hash
A new upload is kept at `<data>/packages/blobs/<aa>/<sha256>`, once, whatever
organization uploaded it (an upload still needs the whole file, so this tells
a tenant nothing about another). Files of ADR-0092 stay where they are. A file
is removed when the last catalog row naming it is deleted; an upload and a
delete of the same hash are serialized by a database advisory lock.

A package **cannot be deleted while something deploys it**: a software
policy, a scheduled task, or a job run that has not finished. The refusal
says which. (Before, the policies were deleted with it.)

**Backups:** `packages/` is inside `/srv/easyrmm/server`, which the backup
guide already copies, so installers are **included**.

### Download
The agent's ordinary signed request (device key, timestamp, nonce: nothing
reusable and nothing that names another device). In addition the server now
serves a package only to a device that **has an unfinished run installing
it**, so access ends with the run. A download that breaks is resumed from the
byte it reached (`?offset=`), a few times within the run, and the SHA-256 of
the whole file is checked before anything runs.

### Deploying
* **Now:** `POST /api/v1/software/packages/{id}/deploy` with devices, a site
  or a device group. The server makes ordinary software jobs for the devices
  that can take it and answers with those it left out and why (another
  platform, no agent, an agent too old, no permission).
* **Later:** a scheduled task's software step, which can now name a private
  package.
* **Keeping it installed:** a software policy, as before.
* **Results:** `GET /api/v1/software/packages/{id}/deployments` lists, per
  device, the latest run: *installed*, *removed*, *failed*, *pending*, or
  *unavailable* (the wait ran out with the device offline), with the exit
  code and a link to the job, whose output keeps its own permission
  (`job.view_sensitive`).

Deploying needs `software.manage` on every device; uploading, editing and
deleting need it on the organization. Each is audited
(`software.package.upload`, `software.catalog.update`,
`software.package.delete`, `device.software_action`).

### Old agents
An agent from before this would ignore the new parameters and, for instance,
run an `.exe` with `/S` instead of its arguments. A job that uses arguments,
an uninstall command, a device-side detection rule or `.msix` requires the
capability `software.private.v2`, so an older agent is refused it with "update
the agent".

## Consequences
* The signer shown for `.msi` and `.msix` is weaker than for `.exe`, and is
  labelled so.
* An operator with `software.manage` can run any program as SYSTEM or root on
  the devices they manage. That was already so for an uploaded `.exe`; the
  uninstall command does not widen it.
* Not proven on a real computer: MSIX provisioning on client Windows.
