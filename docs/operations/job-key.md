# The job key

EasyRMM signs every job and setting it sends to an agent with the **job key**.
Each agent pins the key when it enrolls and then checks every instruction
against it. The design is in
[ADR-0057](../architecture/adr/0057-rotating-the-job-key.md).

Everything is done in **Settings > Job key**, which super administrators see.
Each change asks for a second factor first (a step-up), and each is recorded
in the audit log. The page never shows a key's secret part.

## What the page shows

* **Rotation:** whether one is under way, when it began, when it may be
  finished, and how many agents already report the new key.
* **Keys:** every key, with its fingerprint (the same one `Job key` shows in
  an agent's status), why it was made, when, and its state: *In use*,
  *Rotation under way*, *Older*, *Compromised*, *Lost* or *Seed deleted*.
* **Servers:** the servers running against this database, their versions and
  whether the updater holds one.

## Rotating the key

Choose **Rotate the key…** and give the reason:

| Reason | Use it | What happens |
|---|---|---|
| Planned rotation | On a schedule you keep | A new key is made. Agents trust both and follow by themselves |
| Moving the deployment | Before moving the server to another host | The same, for a move |
| The key leaked | When the key or a backup holding it may be in the wrong hands | Every older key is marked compromised and the new key takes over at once |

A planned rotation or a move is **finished** by you, no sooner than 24 hours
after it began, so that agents that are off for a day still follow. Take a
backup of the database and the encryption key first, then choose **Finish the
rotation…** and tick that you did. Only a leak may start while another rotation
runs; it ends the planned one.

Agents that have not reported the new key when you finish follow when they
next connect.

## Forgetting, losing and recovering a key

* An older key's seed is kept while a device may still trust it, then deleted
  by the server. **Forget** deletes it sooner. Any device that trusts nothing
  newer has to be enrolled again. The newest key cannot be forgotten.
* If a restore or a changed encryption key leaves a key the server cannot open,
  it is marked **Lost**. Put the right encryption key back and choose
  **Recover** on that key, or choose **Replace the lost key…** to make a new
  key that takes over at once; devices that trusted only the lost key then have
  to be enrolled again.

## API

`GET /api/v1/settings/job-key` and `POST` to `/rotate`, `/finish`, `/forget`,
`/replace-lost` and `/recover` under it. Every route needs `settings.manage`
everywhere, and each `POST` needs a step-up.
