# ADR-0133: Domain and forest trusts, read and checked

* Status: Accepted (2026-12-26). Built; proven only against a stand-in directory and a domain without trusts
  (see *Proof*).
* Asked for by the owner as part of the rest of Active Directory. Everything here is the writer's call.
* Builds on: [ADR-0075](0075-active-directory.md), whose framework, permissions and script rules apply unchanged.

## Context

A trust lets accounts of another domain or forest be used in this one. Most managed networks are a single domain
with no trusts, but where there is one, a broken trust shows as sign-ins that fail for no visible reason.

## Decision

Two read actions on a domain controller, both `ad.view`, shown as a "Trusts" section of the Directory view.

* `active_directory.trust_list`: `Get-ADTrust -Filter *`. Partner, direction, type, transitivity, selective
  authentication, SID filtering flags, when created and changed. Inside a forest the directory does not record
  whether a trust is parent-child, tree-root or shortcut; the script tells them apart by the domain names. A
  trust whose direction is `Disabled` is shown as turned off; that and the check below are its state.
* `active_directory.trust_verify`: only for a partner that is in the domain's own trust list (anything else is
  `not_found` before any program runs). Two checks, neither needing the partner's credentials:
  * `nltest /dsgetdc:<partner> /force` proves that DNS and the network lead this controller to a controller of
    the partner. It proves nothing about the trust itself.
  * `nltest /sc_verify:<partner>` proves that this controller can authenticate to the partner with the trust's
    password. It is only meaningful where this domain trusts the partner (outgoing or both ways); an incoming
    trust is checked from the partner's side. Microsoft documents that it rebuilds a channel that does not work.
    That is what Netlogon does on demand anyway and changes nothing about the trust, so it stays a read.

  Neither check proves that a given user can reach a given resource: permissions, selective authentication and
  SID filtering still apply. A Kerberos realm (MIT) is listed but not checked. Status numbers are read rather than
  words, so a translated Windows answers the same way.

`netdom trust /verify` was not used: without the other side's credentials it adds nothing to `nltest`.

## Not built

* **Creating or removing a trust.** It needs an administrator of the other side and is rare. Active Directory
  Domains and Trusts does it; the section says so.
* **Changing selective authentication or SID filtering.** A wrong value either locks out the partner's users or
  opens the domain to identifiers it should refuse. No write is offered.

## Proof

The test lab is a single-domain forest. The empty list and the refusal of an unknown partner are what a real
controller can show there. A domain with trusts, and the answers of `nltest` for a working and a broken trust,
are covered by the stand-in module (`scripts/ci/winmod-ad`) and by `testdata/documented`, written from Microsoft's
documented output. **No real trust has been tested.**
