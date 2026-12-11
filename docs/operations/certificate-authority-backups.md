# Certificate authority backups

Back up and restore a Windows certificate authority (AD CS) from the console. The server keeps the backups; the CA's computer makes them and takes them back. This page is the server side. See ADR-0103.

## What a backup holds

* The CA database and its logs, the CertSvc configuration, the CA certificate hashes, the published template list, the last CRL number and a manifest.
* **With the key** (your choice, per CA): the CA certificate and private key in a `.p12`. A password protects it. The CA's computer makes the password and seals it to your organization's key, so it reaches the server only sealed. It is kept in the keystore as a credential of kind `ca_backup`. Nothing else encrypts the files on the server's disk.
* Not included: Web Enrollment, NDES, the OCSP responder, custom policy or exit modules, and a key held in an HSM (that backup is database-only).

## Who can hold the key

Whoever has a key-bearing backup and its password can issue certificates as the CA. For an enterprise CA that means signing in as anyone in the forest. Treat the server like a domain controller if you turn this on. Because of that:

* Turning the key on needs `ca.manage`, a step-up and the CA's name typed.
* Download and show-password need `ca.manage`, a step-up and a reason, and raise a critical alert on the computer.
* Where the organization has the **two-person rule** on (Settings, Keystore), each download link and each showing of the password also needs a second person (a Recovery Key Approver) to approve first. An approval is good for one use within an hour.

## Policy and schedule

Per CA: schedule (daily, weekly, monthly or every hour or more, in the site's time zone), how many backups to keep (1 to 90, 14 by default), how many copies stay on the CA (0 to 3, 1 by default) and whether the key is included. The key choice has no default. The newest verified backup is never deleted by retention. A backup is overdue when two scheduled runs pass without one, which raises `ca_backup_overdue`. A failed backup raises `ca_backup_failed`.

A scheduled backup only runs for an organization inside the server's development scope when one is set.

## Verify

* **Structure** (needs no keystore): the files are sent to the CA's computer and their hashes, archives and database files are checked.
* **Key** (needs the keystore open): the password is opened for the check and the key's thumbprint must be one of the CA's certificate hashes recorded in the backup.

## Download

Ask for a link (`POST /api/v1/ca-backups/{id}/download-link`). It works once, for five minutes, and only in the same signed-in session. The zip holds the parts and the manifest.

## Restore in place

Needs `ca.manage`, a step-up, the computer's name typed and the CA's name typed. No keystore is needed. The CA must be the same one (its certificate hash must be in the backup's history) and the computer the same. The server sends the parts and the list of revocations EasyRMM itself made since the backup, so they are made again; the computer also finds the ones made outside EasyRMM unless its database will not open (then you must acknowledge they cannot be re-applied). The restore runs as a task on the computer with a journal; a restart in the middle rolls back. The console shows the restore's status and, when it fails, the reason. Restoring onto a rebuilt server is a later release.

## Where the files are

`<data>/ca-backups/<organization>/<backup>/`, mode 0600 in a 0700 folder. This is inside `/srv/easyrmm/server`, so the usual backup includes it. Plan disk for backups times retention. A file the computer hands back is at most 64 MiB.

## Alerts and audit

Alerts: `ca_backup_failed`, `ca_backup_overdue`, `ca_backup_key_download`, `ca_backup_password_shown`. Every step is audited (`ca_backup.*`, `ca_restore.*`); no row holds a password, a file name or a certificate.
