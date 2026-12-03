# feat/slack-teams-channels

## For the changelog
* Slack and Microsoft Teams notification channels (ADR-0053 slice 5): add, edit
  (rename, replace the address), test, turn off, delete, share and approve like
  the other kinds, for the platform or one organization.
* Slack gets a Block Kit message, Teams an Adaptive Card (Workflows webhook).
  Both get what email gets (digests of alerts, site outages, notices, tests),
  with names defanged, cut to the services' size limits and ending in
  "...and N more".
* The address is a secret: sealed, never shown again, never in the audit or
  server log or in an error. No signing secret, no certificate authority.
* Teams addresses: Workflows (Power Automate) on `*.logic.azure.com` and
  `*.api.powerplatform.com`, with `/workflows/` and `sig`. Retired Office 365
  connector addresses are refused with a sentence that says so. Slack:
  `hooks.slack.com` and `hooks.slack-gov.com` `/services/T/B/x`.
* Migration `90401_slack_teams_channels.sql` widens the kind check.

## Proven
* `server/internal/notify/chat_test.go`: exact JSON payloads for Slack and
  Teams (digest, test message), every message kind renders, defanging and
  escaping, size budgets, address forms.
* `server/internal/notify/chat_integration_test.go` (real PostgreSQL, TLS
  httptest receivers): test-send arrives with the exact payload and no
  signature headers; address never in channel JSON, logs or audit; reveal
  refused; organization channel refused loopback (same policy as a webhook);
  digest queued and sent, 429 retry-after and 404 failing handled; off and
  delete. `web/src/pages/notifications/channels.test.tsx`: add Slack/Teams, edit.

## Not done
* Nothing was sent to a real Slack workspace or Teams tenant. Teams hosts for
  national clouds (`logic.azure.us` and so on) are not accepted; add them if
  an operator needs them.
* Rules still treat Slack and Teams like email (digests); there is no per-rule
  option to send single alert events to them.
