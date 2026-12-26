# ADR-0135: Group managed service accounts

* Status: Accepted (2026-12-26); built.
* Asked for by the owner as part of the rest of Active Directory. Everything below is the writer's call and the owner
  can overturn it.
* Builds on: [ADR-0075](0075-active-directory.md) (the Active Directory module: scripts, guard, credential, step-up).

## Context

A group managed service account (gMSA) is an account whose password Windows makes and rotates itself; the computers
allowed to use it fetch it from a domain controller. Making one needs a KDS root key, which exists once per forest.

## Decision

* The Directory view of a domain controller has a **Service accounts** section: the state of the KDS root key and the
  group managed service accounts, with create, change and delete.
* The password (`msDS-ManagedPassword`) is never asked for. A test holds the scripts to that.
* Reading needs `ad.view`. Changing needs `ad.manage`. Creating takes a typed confirmation. Changing who may use an
  account, deleting it and creating the root key also take a step-up, because whoever may use an account can act as it.
* Only computers and groups can be allowed. Domain Users, Domain Guests and Domain Computers are refused.
* An account that is in a privileged group (or has `adminCount` set) is shown and never changed: letting one more
  computer read its password would hand out the group.
* A name already in use, and a service principal name another account in the forest has, are refused before anything
  is created.
* The password interval is set at creation only; Windows does not let it change later.
* **The root key** is offered only when there is none, and confirmed with the forest's name. It is made with
  `Add-KdsRootKey -EffectiveImmediately`, so that the domain controllers' own 10-hour wait applies and every
  controller has the key before it is used. Without a time the cmdlet dates the key ten days ahead. The console shows
  the time from which the key works. The lab-only shortcut (dating the key 10 hours back) is not offered.
* `Add-KdsRootKey` takes no credential, so this one action runs as the agent's own account (SYSTEM on the controller,
  which has full control of the key container), not with the organization's Active Directory account.
* Testing an account on a member computer (`Test-ADServiceAccount`) is not offered: it needs the Active Directory
  PowerShell module on that computer.

## Consequences

The changes are audited with the computers and groups asked for; a change also records who could use the account and
which service principal names it had before.
