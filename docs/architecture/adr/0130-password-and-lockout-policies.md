# ADR-0130: Password and lockout policies

* Status: Accepted (2026-12-26); built.
* Related: [ADR-0075](0075-active-directory.md) (the Active Directory module, its guard and permissions),
  [ADR-0083](0083-group-policy-management-and-editing.md) (Group Policy).

## Context
The Directory view showed one line about the domain's password policy. Fine-grained policies, which only the
directory's own tools and PowerShell show, were not visible at all, and neither was which policy counts for a
person.

## Decision

1. **Actions.** Eight fixed actions of the Active Directory module, named `lockout_policy_*`: `read` (the domain's
   policy and the fine-grained ones), `user` (the policy that counts for one user), `default_set`, `create`, `set`,
   `delete`, `apply` and `unapply`. Reads need `ad.view`, changes `ad.manage`.
2. **Confirmation.** `default_set` changes a domain-wide setting and `delete` loses a policy: both need a step-up
   and a typed confirmation (the domain's name, the policy's name). The others are confirmed without a step-up.
3. **Whole policies.** A change sends every setting, checked on the server for range and for what one requires of
   another. The result keeps the old settings in one line, which the audit row records.
4. **Protected targets.** A policy is never applied to or removed from a protected account or group, and a policy
   that applies to one is not changed or deleted: a weaker lockout or length for administrators is a change to
   them (ADR-0075 section 4). A service account needs the second confirmation. A policy is applied only to a user
   or a global security group, the two it works on.
5. **Group Policy.** The primary domain controller writes the account policy of the Group Policies linked at the
   domain back over the domain's own values. The read looks, in this controller's SYSVOL, for linked policies that
   set them, and the console names them before and after a change. Nothing in SYSVOL is written (ADR-0083); to make
   a change last where such a policy exists, it is made in that Group Policy.

## Consequences
* A policy for administrators is managed with the directory's own tools, not here.
* Where the Default Domain Policy sets the account policy, which is the usual case, `default_set` holds only until
  Group Policy is applied again. The console says so rather than refusing the change.
