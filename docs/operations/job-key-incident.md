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
5. **Watch the devices.** The **Devices** card on the same page counts the
   devices by state and how many of each are offline. Choose a state to list
   them. *Current* trusts the new key and nothing else. *Moving* and *On an
   older key* follow by themselves, when they are online. *Not reporting* is
   an older agent build, or one that has not connected since. Act only on
   *Needs re-pinning* and *Trusts an unknown key*: open the device. Its page
   has a **Signing key** card with a command to run on the computer, and
   **Open terminal** where remote access is connected. The command gives the
   agent the current key. It is the one step that has to run on the computer
   itself, because an agent that trusts no key the server can sign with
   refuses everything the server sends.
6. **Forget the compromised keys.** In **Keys**, choose **Forget** on each
   older key and confirm. The server deletes its secret part. The newest key
   cannot be forgotten. If the page names devices that then need re-pinning,
   they trusted only that key: give them the key from their page (step 5), or
   enroll them again (uninstall the agent, then install it with the install
   command).
7. **Look at the audit log** (**Audit**, action `job_key`). Each rotation and
   each forgotten key is one record, with who did it.

## After the incident

* Any device whose path the other person could reach may have run what it
  should not have. Look in each device's **Logs** and the **Audit** log, and
  uninstall and enroll again the ones you cannot trust. It comes back as a
  new device.
* Take a new backup of the database and `.env`
  ([backup-restore.md](backup-restore.md)).

## The other credentials a leak gives

A backup set holds more than the job key. The next steps are on the same page,
under **Job key**, and each needs your second factor. Each can be undone until
you finish it.

### MeshCentral's keys

Choose **Replace the keys…** in the card *MeshCentral's keys*. New login and
session keys are made, MeshCentral restarts by itself and the server follows,
so remote sessions that are open end. The old keys are kept sealed. When the
card says MeshCentral accepted the new keys, choose **Finish** to delete the
old keys. If remote access does not come back, choose **Roll back** (the old
keys may have leaked, so do that only to get access back), or **Apply again**
when the card says the keys are saved but not applied. MeshCentral's own
identity changes only if its data directory leaked: rebuild the host and
install MeshAgent again everywhere
([backup-restore.md](backup-restore.md)).

### The certificate authority

Only when the server uses its own authority (the default for an install on an
IP address). The card *The certificate authority* has the steps:

1. **Make a new authority…** makes one and a new server key. Nothing changes for
   the agents yet: each is asked to trust the new authority beside the old one,
   through the same channel as every other instruction. The card counts the
   agents that trust the old one only, both, and the new one only. **Ask the
   agents again** for those that were off. An agent that has not reported its
   authorities counts as on the old one only; update it first.
2. **Switch to the new authority…** is allowed when no agent seen in the last 30
   days trusts the old authority alone. **Switch anyway…** cuts those agents
   off: they have to be uninstalled and installed again. The server restarts by
   itself, two seconds after it answers, and the page reconnects. If the server
   was started without a restart policy (Docker's `unless-stopped`), start it by
   hand. Install commands change, because they pin the server's key.
3. Repair each **patching agent** from its device page: it was installed with the
   old authority and is not counted above.
4. **Finish** deletes the old authority's key. **Roll back** before that puts
   the old one back (after the switch, the server restarts again).

Agents keep the old authority in the list they trust until they are installed
again. The job key, not the authority, is what stops anyone running code on
them, which is why the job key comes first.

### What stays readable with the leaked encryption key

Replace each at its source: authenticator apps enrolled again, single sign-on
client secrets changed at the provider, audit forwarding credentials replaced,
deployment and approval tokens revoked and made again
([docker.md](../deployment/docker.md#rotating-the-encryption-key)).

## Host steps that remain

Two steps cannot be done from the console, because the server does not hold
what they change. Both belong to the patching engine, which runs in its own
container with its own volume, and the server cannot write `.env` or restart
containers.

* **The statements key.** If `.env` leaked, empty `EASYRMM_PATCHING_KEY` in it,
  run `setup.sh` again (it makes a new one) and `docker compose up -d`
  ([patching.md](patching.md)). The server and the engine must start with the
  same key, which is why one command restarts both.
* **The engine's own key ring**, if its data directory leaked: move
  `/srv/easyrmm/easypatch/keys` aside and start the engine, which makes a new
  ring. Then enter again, in **Patching settings**, the mail password, the
  Slack and Teams webhook URLs and the webhook signing keys, after replacing
  each at its source.

EasyPatch agents hold only their own public keys on the engine's side, so
nothing in the set lets anyone act as one.

## Drilling it

[scripts/drill/job-key.sh](../../scripts/drill/job-key.sh) follows these steps
on a disposable deployment with a real agent, through the console's API
([drills](../development/drills.md#job-key-incident)).
