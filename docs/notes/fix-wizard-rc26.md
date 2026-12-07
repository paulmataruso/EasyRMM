# fix/wizard-rc26

Three bugs from the rc.26 real-machine proof of the firewall wizard.

## Changelog

- **The wizard preview shows.** The change list leaves out `previewed` rows, but the wizard reads its preview from `recent`.
  `GET /firewall/policy` now puts the computer's newest preview first in `recent` (`changes.PreviewOf`). Apply was never affected.
- **A change the host never answered for no longer blocks the computer.**
  - Cause: the server reads the host's record two minutes after a change's deadline, and set the next read an hour away before it
    sent the job. A read that failed to land (computer busy, job failed) left the change `armed` for at least an hour, and an armed
    change blocks every other change on that computer.
  - Fix: a failed read is tried again after five minutes, and a change more than 20 minutes past its deadline becomes `unknown`
    (it no longer blocks), with one last status read sent. If the host answers, its word replaces the `unknown`.
  - Records already stuck on a live install heal on their own: the sweep runs every five seconds on the server, so the first pass after
    the upgrade moves them to `unknown`. No SQL and no hand step.
- **A description edit on a Windows rule is seen and checked.**
  - Cause: the script did send the description to the host, but the rules list never returned it and the edit form always started
    with an empty description, so the edit looked lost, and a cleared description was never sent.
  - Fix: the rules list returns the description; the form starts from it and sends it only when it changed (also when cleared); the
    `rule_update` and `foreign_update` scripts read the description back, and a foreign rule is put back if the host did not keep it.
  - Linux: not affected. A Linux rule has a comment that travels inside the whole rule on every replace (proof F-L2 passed).

## Proven

- Go integration tests (real database): preview shown in `recent`; overdue change stays armed inside the grace period, becomes
  `unknown` after it, stops blocking, one status read, a late host word overrides the unknown; a read is retried in five minutes.
- Web: type check and vitest for the rule form.
- Not proven on a real Windows computer (no machine used): the read-back of the description in PowerShell.
