# Notification channels

EasyRMM sends its notifications through channels: an email to a list of
people, a message in Slack or Microsoft Teams, or a signed webhook for another system. This is the part of
[ADR-0053](../architecture/adr/0053-one-notification-sender.md) built so far
(slice 3): the channels, the sender, notices and the address policy. Rules
that decide what each channel is told come with device alert rules.

## Who manages what

* An organization's channels are its administrators' (`notification.manage`
  in that organization), under the organization's **Notifications** tab.
* The platform's channels are super administrators', under **Settings →
  Notifications**. A platform channel is used by an organization only once a
  super administrator has shared it with that organization; its
  administrators see its name and kind and nothing else.
* Maintenance windows belong to sites. They are added and deleted on the
  **Maintenance windows** tab of a site, or of its organization for any of its
  sites.
* Every change, test, share, approval and view of a secret is in the audit
  log. The log holds a webhook's host and port, never its address or secret.

## Email channels

One to 20 recipients. EasyRMM sends one message to each, through the mail
server in **Settings → Notifications → Mail server**. A retry goes only to
the recipients who did not accept the message. Notification mail stops at
80% of the mail server's day so that invitations and password resets always
have room (see [Mail](mail.md)).

## Slack and Microsoft Teams channels

Add one under **Add channel**, choosing Slack or Microsoft Teams, and paste
its web address. They are read by people, so they get what email gets: one
message that gathers the alerts, not one message an alert, unless a rule
asks otherwise: tick **Send each alert to Slack and Teams on its own** in the
rule and each alert (opening, resolving, reminder) goes as its own message. Whatever an email
says, a Slack or Teams channel says in the same words, with a button to open
the alerts. A channel can be renamed, turned off, deleted and tested like any
other, and **Edit** replaces its address.

The address is a secret in itself (the secret is in its path or query). It is
stored sealed, never shown again (not even to the person who added it), never
in the audit log or the server's log, and never in an error. To change it,
paste a new one.

* **Slack**: an incoming webhook, `https://hooks.slack.com/services/T…/B…/…`
  (or `hooks.slack-gov.com`), made in a Slack app under Incoming Webhooks.
  The message is Block Kit. Slack's Workflow Builder addresses
  (`/triggers/…`) take no Block Kit and are refused.
* **Microsoft Teams**: a Workflows (Power Automate) address, made in Teams
  with the "Post to a channel when a webhook request is received" template.
  EasyRMM takes addresses on `*.logic.azure.com` and
  `*.api.powerplatform.com` that hold a `/workflows/` path and a `sig`. The
  old Office 365 connector addresses (`*.webhook.office.com`,
  `outlook.office.com/webhook/…`) are retired by Microsoft and are refused
  with a sentence that says so. The message is an Adaptive Card.

Names that come from computers or people are shown as plain text: a name that
holds a link, a `www.` name or an email address has its dots and at signs in
brackets, and nothing in a name can mention anyone or format the message. A
long message is cut to Slack's and Teams' limits and ends with "…and N more".
The address policy below, retries, back-off and the delivery log work as for
a webhook; an organization's Slack or Teams channel to a private address needs
a super administrator's approval just like a webhook. A Slack or Teams
channel has no signing secret and no certificate authority.

## Webhooks

A webhook receives `POST` requests with a JSON body and these headers:

| Header | Value |
|---|---|
| `X-EasyRMM-Signature` | `t=<unix seconds>,v1=<hex HMAC-SHA256>` of `t`, a dot and the raw body, keyed by the channel's signing secret (the text, as UTF-8) |
| `X-EasyRMM-Event` | The event, such as `test` or `notices.opened` |
| `X-EasyRMM-Delivery` | The delivery's ID, the same on every attempt: a receiver that sees it twice may drop the copy |

A receiver should compare the signature in constant time and refuse a `t`
more than five minutes from its clock. **Show secret** shows the address and
the secret again (and is recorded); **Replace secret** replaces it at once.

The body has `event`, `deliveryId`, `sentAt`, `subject`, `summary`, `alerts`
(empty for notices), `moreCount`, `consoleUrl` and `source` (`easyrmm`), and
`notice` for a notice.

Any answer in the `2xx` range is success. `408`, `425`, `429` (its
`Retry-After` is honored, up to an hour) and `5xx` are tried again, from a
minute, doubling to an hour, for 24 hours. `401`, `403`, `404` and `410` mark
the channel failing at once; other `4xx` answers fail that message. A redirect
is a failure: use the final address.

## The address policy

An organization's webhook is an outbound connection the server makes on its
administrators' say, so it is checked on every address dialed, after the name
is resolved, and the connection goes to the address that was checked.

* **Refused always**: loopback, link-local (cloud metadata), multicast,
  reserved, documentation and similar ranges, every cloud metadata address,
  the server's own addresses and its own names. An IPv4 address carried inside
  IPv6 (mapped, NAT64, 6to4) is checked as both.
* **Refused until a super administrator approves it for that channel**:
  private addresses (`10/8`, `172.16/12`, `192.168/16`, CGNAT, ULA), every
  network on the server's own interfaces, and every destination the server
  routes other than by its default route. The channel says it is waiting for
  approval, and super administrators see the request with the addresses the
  host resolves to; they may widen a single address to a network. Changing the
  host or port clears the approval.
* HTTPS only, TLS 1.2 or later, the host name verified; no proxy, no redirects.
  A receiver with a private certificate is trusted through the channel's own
  certificate authority (a self-signed certificate is its own authority). There
  is no "do not verify".

The platform's own destinations keep the older rule: loopback and private
addresses are allowed; link-local and metadata addresses are refused.

## Server or workstation

A rule can be about servers only or workstations only. EasyRMM works out each
device's kind: from what the agent reports, then from the operating system's
description (Linux is a server, a Windows Server edition is a server, other
Windows and macOS are workstations). To set it yourself, open the device and
press **Device kind…**, or right-click the device in the tree and choose
**Device kind…**. What you set wins, is written to the audit log, and shows on
the device page; **Work it out** hands it back. It needs the `monitoring.manage`
right at the device's site.

## Limits

Per organization, changed by a super administrator: 20 channels, 20 tests an
hour and 600 messages an hour (a webhook is one message, an email one per
recipient). Messages over the hour wait for room, up to 24 hours, and the
organization is told. A channel takes one test every 30 seconds.

## Notices

A channel that has failed for 15 minutes without a success, given up on a
message, or been answered permanently shows as failing, with a notice; so do
messages not sent, a quota reached and a destination waiting for approval.
They are acknowledged on the channels page.
