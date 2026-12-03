# fix/followups-a

Written as items are built; see the report of the branch.

## Both agents (ADR-0096)
- Changed: the package warning names the `.deb` or `.rpm` gap (new `format` field of `/patching/package-gaps`); a new
  alert `patching_agent_missing` for a device that stays without a linked EasyPatch agent for 4 hours (migration
  `93502_patching_agent_gap_alert.sql`, judged every minute by the patching service); rules can pick it as a condition.
- Also fixed: the monitoring reconcile step resolved policy-less alerts (compliance kinds) as "policy_deleted"; it now leaves
  the policy-less kinds alone.
- Proven: unit test for the deb/rpm gap choice; integration test of the alert (grace, no duplicate, resolves when linked).
- Not done: the grace period is fixed at 4 hours, not a setting.

## Device kind in the console (ADR-0053)
- Changed: the device JSON gains `kind`, `kindSet` and `canSetKind` (`devices.Kind` moved here from `notify.DeviceKind`);
  the device page has a **Device kind…** button and the tree row's right-click menu has the same item, both opening one
  dialog (Server, Workstation, Work it out) that calls `PUT /devices/{id}/kind`. The page subtitle says the kind.
- Proven: Go integration test of the fields and who is offered it; web tests for the page, the menu on three sections,
  focus back to the row, a refusal, and no control without the right.
- Not done: the tree's device list view does not yet show the kind; no bulk kind change.

## Scripts output card focus
- The row already got focus back on Close; the test now also covers Escape and a run started through the Run dialog.
  No code change.

## Single alerts for Slack and Teams (ADR-0053)
- Changed: rules gain `singleAlerts` (migration `93501_notification_single_alerts.sql`); with it on, each
  alert event goes to the rule's Slack/Teams channels as its own delivery, not in a digest. Console: a checkbox in the rule form.
- Proven: integration test for the queue (events vs digest); rule form test. Not tried against a real Slack or Teams.
