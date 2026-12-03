# When the job key may have leaked

Use this page when a backup, a copy of the server's files, or the server
itself may have been in the wrong hands. The job key signs every job and
setting EasyRMM sends to an agent; whoever holds it and can reach an agent
could run code on it. The page on [the job key](job-key.md) says how the key
works. The design is in
[ADR-0057](../architecture/adr/0057-rotating-the-job-key.md). Everything below
is done in the console, in **Settings > Job key**, as a super administrator.

## What leaked decides what to do

| What leaked | The job key | What to do |
|---|---|---|
| A database dump alone | Safe: the key's secret part is sealed in the database | Nothing to rotate. Plan a rotation if you are unsure |
| `.env` alone | Safe: the secret part is in the database | Rotate the encryption key ([docker.md](../deployment/docker.md#rotating-the-encryption-key)), then do a planned rotation, since an older database backup opens with that `.env` |
| `.env` and a database dump together | Leaked | Follow the steps below |
| The server itself | Leaked | Rebuild the server from a known state and restore a backup from before the break-in ([backup-restore.md](backup-restore.md)), then follow the steps below |

## The steps

1. **Close off the cause first.** Take the leaked copy out of reach, or
   rebuild the server. A new key made on a server the other person still
   controls is leaked as it is made.
2. **Rotate the encryption key** if `.env` leaked, as
   [docker.md](../deployment/docker.md#rotating-the-encryption-key) says.
   Do it before the next step: a key sealed with the old encryption key is
   leaked as it is made.
3. **Open Settings > Job key** and choose **Rotate the key…** (or **Rotate for
   a leak…** while a planned rotation runs). Choose *The key leaked*, tick that
   you understand, and confirm. The console asks for your second factor first.
   Every older key is marked **Compromised** at once and the new key is in
   use. A planned rotation that was under way ends.
4. **Wait for the agents.** Agents that are online trust the new key within
   about three minutes. An agent that is off follows when it next connects. The
   old key never signs for an agent again, so a job sent meanwhile to an agent
   that has not followed yet fails with "The job's signature does not verify";
   send it again after the agent follows.
5. **Check one agent.** Run any script on a device that was online. When it
   succeeds, that agent follows the new key.
6. **Forget the compromised keys.** In **Keys**, choose **Forget** on each
   older key and confirm. The server deletes its secret part. The newest key
   cannot be forgotten. If the page names devices that then need re-pinning,
   they trusted only that key: enroll them again (uninstall the agent, then
   install it with the install command).
7. **Look at the audit log** (**Audit**, action `job_key`). Each rotation and
   each forgotten key is one record, with who did it.

## After the incident

* Any device whose path the other person could reach may have run what it
  should not have. Look in each device's **Logs** and the **Audit** log, and
  uninstall and enroll again the ones you cannot trust. It comes back as a
  new device.
* Take a new backup of the database and `.env`
  ([backup-restore.md](backup-restore.md)).

## Not in the console yet

The devices' states on the job key page (which agents trust which key), and
replacing the server's own certificate authority, MeshCentral's keys and the
patching engine's credentials after a leak, are not built. Until they are, the
steps for those are in the ADR's "After a leaked backup set" section and use
host commands.

## Drilling it

[scripts/drill/job-key.sh](../../scripts/drill/job-key.sh) follows these steps
on a disposable deployment with a real agent, through the console's API
([drills](../development/drills.md#job-key-incident)).
