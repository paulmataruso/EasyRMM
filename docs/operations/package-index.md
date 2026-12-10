# Package search index and package managers

## Package search

The package picker (every "Package ID" field) answers from the server's own index, so suggestions appear at once without
a computer. The index covers winget, Chocolatey, apt (Ubuntu, Debian) and dnf (Fedora, AlmaLinux, Rocky) for the OS
releases your computers run. For apt and dnf the release comes from the computer being worked on, else from the release
most of your computers run.

* It refreshes by itself every day, and a new release is filled within the hour after a computer of it reports.
* Under the field, "Package index from ..." and **Refresh index** load it again now (needs `software.manage`; it runs in
  the background for a few minutes).
* **Search on a computer** still searches that computer's own lists, for private feeds.
* Settings, General, "Package lookups" turns every lookup from the server off, including this refresh. The server needs
  https access to cdn.winget.microsoft.com, community.chocolatey.org, archive.ubuntu.com, deb.debian.org,
  dl.fedoraproject.org, repo.almalinux.org and dl.rockylinux.org.
* `GET /api/v1/software/package-index` shows each index: rows, when loaded, the last error.

## winget and Chocolatey on Windows

The server has each online Windows computer install and verify both, shortly after the agent enrols, and again when one is
missing or broken (every 6 hours, backing off to 72; healthy computers are re-verified weekly). The device page, Software
tab, shows "Package managers" with the state and a **Repair** button. The computer needs internet access; without it the
card shows why, and the agent install is never affected. A computer with an older agent shows "does not report" until it
is updated. Chocolatey needs .NET Framework 4.8 (a restart may be needed).
