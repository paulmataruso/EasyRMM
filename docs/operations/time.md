# Time

Wrong clocks and time zones break more than the time on a screen. A computer whose clock is more than five minutes from the server's is refused by the server
(`clock_skew`), so it cannot check in, and it shows as silent. EasyRMM keeps the time servers and the time zone of your Windows and Linux computers, shows how every
computer stands, and says so plainly when the server is refusing one for its clock. The design is in
[ADR-0086, amendment 1](../architecture/adr/0086-ntp-and-laps-modules.md).

Everything here is done in the console. You need `device.view` to see it and `device.configure` to change it.

## The Time tab of an organization, site or group

Open an organization, a site or a group and choose **Time**.

* The tiles count the computers, how many are in step with their policy, how many need attention, and how many the server is refusing for their clock.
* **Time policy** is the policy set at this level: the **time servers**, a **Windows time zone** (a Windows ID such as `Eastern Standard Time`), a **Linux time zone**
  (a name such as `America/New_York`), and whether the time servers may be set on domain computers. Leave a field empty and EasyRMM leaves that setting alone.
* A computer is covered by the most specific policy that is on: its own, then its group's, its site's, its organization's. They do not merge.
* **Apply now** brings every computer in this scope to its policy at once, without waiting for the server's next pass.
* There is no button to read the computers: the tab asks each online computer that has no report, or an old one, for its time state when it opens, and the table fills
  in as the reports come.
* **Clock alerts** makes the two alert policies below with one click.
* The table lists each computer with the policy that covers it, its state, its time zone, its time source, how far its clock is from the source and when it was read.

| State | Means | What to do |
|---|---|---|
| **In step** | The computer's time zone and time servers match its policy | Nothing |
| **Differs** | They differ; the server sets them within ten minutes | Nothing, or press Apply now |
| **Needs a decision** | The only difference is one the server will not change itself: the time servers of a domain computer, or a Linux computer with no chrony or systemd-timesyncd | See below |
| **Did not take** | The server tried three times and the computer still differs | Open the computer's Time tab: *Last refusal* says why. Fix it, then press Apply now |
| **Not read yet** | The computer has not reported its time yet (it is offline, or the read is on its way) | Nothing; it appears when the computer answers |
| **No policy** | No policy covers it | Add one |

## Keeping a policy

The server compares each covered computer with its policy every ten minutes. It sets what differs on computers that are online, at most once an hour for each, and
gives up after three tries in a row until someone presses **Apply now** or changes the policy. Removing a policy leaves the computers as they are; nothing sets them back.

**Windows.** The time zone is set with `Set-TimeZone` and the time servers through the Windows Time service (`ntp.set_timezone`, `ntp.set_ntp_server`), the same
actions as the computer's own Time tab. The server reads every online Windows computer once an hour (`ntp.status`, with or without a policy: the clock alerts judge that
reading), and again right after it sets something.

**Linux.** EasyRMM sets the time zone with `timedatectl` and the time servers of **chrony** or **systemd-timesyncd**. It installs nothing: a computer with neither (or
with ntpd) is shown as *Needs a decision* and keeps its servers; its time zone is still set. For timesyncd it writes
`/etc/systemd/timesyncd.conf.d/easyrmm.conf`. For chrony it writes `easyrmm.sources` in chrony's `sourcedir` (or `easyrmm.conf` in `/etc/chrony/conf.d` or
`/etc/chrony.d`) with the servers marked `prefer`; the distribution's own pool servers stay as fallbacks. If the service does not take the change, the old file is put
back. The computer's own Time tab shows what the computer reported: the time zone, the time service, whether it is synchronized, its source and its offset.

## Domain computers

A computer in a domain takes its time from the domain (NT5DS). A manual time source on a member server or a domain controller can put it out of step with the domain
controllers. The only computer meant to use an outside source is the **PDC emulator**.

* A policy leaves the time servers of domain computers alone, and still sets their time zone, unless its author ticks **Set the time servers on domain members and
  domain controllers too**. Those computers then show *Needs a decision*.
* On a domain computer's own Time tab, **Set NTP server** asks you to tick **Set it anyway**. The check is also made on the computer: without the confirmation the
  action refuses, whatever sent it, and says why.
* The PDC emulator is never asked.

## Clock alerts

* **Clock is wrong** is raised by the server itself. When a signed request is refused for its clock and its signature is the device's own, the server counts it
  (how many, the first and last time, how far off and which way). While the last refusal is less than ten minutes old, the device has one critical alert that says,
  for example, *"This computer's clock is 2.0 hours behind the server's, and the server has refused its agent 31 times since 06:00 UTC"*, and sends you to the
  Time tab. The usual cause is a wrong time zone. It resolves ten minutes after the last refusal, which is when the agent connects again. While it is open, *EasyRMM agent
  silent* does not open for the device. Notification rules can match it like any other alert (kind *Clock is wrong*).
* **Clock drift** and **Clock not synchronized** are alert policies for Windows computers, made with *Add the alert* on the Time tab (or in the alert policies like
  any other). Drift opens when the clock is 10 seconds or more from its source (change the number in the policy, 1 to 100). Not synchronized opens when the Windows Time
  service is not running or follows no source for 30 minutes.

## Where it is audited

Creating, changing and removing a policy: `ntp.policy_create`, `ntp.policy_update`, `ntp.policy_delete`. Apply now: `ntp.apply`, with the number of computers and what
was done to them. Each job the server starts has its own job audit row (`winmod.ntp.set_ntp_server`, `device.linux_ntp`...), marked automatic when the sweep started it.
