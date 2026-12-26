# ADR-0127: The Active Directory Recycle Bin in the console

* Status: Accepted (2026-12-26); built.
* Asked for by the owner (2026-12-26) as part of the rest of Active Directory and its server roles. The choices below are
  the writer's and the owner can overturn them.
* Builds on: [ADR-0075](0075-active-directory.md) (the Directory tab, the actions, the protected-target guard, the
  organization's Active Directory account).

## Decision

Three actions of the Active Directory module, shown as a "Recycle Bin" section of the Directory tab.

| Action | Permission | Asks for |
|---|---|---|
| `recyclebin_list` | `ad.view` | nothing (read-through, like the user list) |
| `recyclebin_restore` | `ad.manage` | typed confirmation and step-up |
| `recyclebin_enable` | `ad.manage` | the forest's name and step-up |

* **List.** Whether the feature has an enabled scope, the deleted-object lifetime (`msDS-DeletedObjectLifetime`, else
  `tombstoneLifetime`, else 60 days) and, only when it is on, the objects directly in the domain's Deleted Objects
  container that are not yet recycled. The directory keeps no order for them and a filter is never built from a value, so
  each read takes all of them and narrows, sorts (newest first, then GUID) and cuts the page in the script. The cursor is
  the last row's deletion time and GUID. The cost grows with the number of deleted objects, not with the page; a domain
  with very many of them would need a directory-side filter.
* **Restore** is by object GUID (an organizational unit has no SID), to the last known parent or a chosen unit, under the
  same target rules as other writes (never the Domain Controllers container). Refused when the Recycle Bin is off, when the
  parent is deleted and no unit was chosen, and when a live object holds the same sign-in name or the same name in the
  target.
* **Protection.** A restore returns the object's memberships, so the groups it was in count: an object that was in a
  protected group, that carries `adminCount`, whose primary group is protected (domain controllers) or that is a managed
  service account is refused; a service account needs the second confirmation. Computer accounts may be restored, unlike
  the guard's rule for other writes: restoring a deleted computer is a main use of the Recycle Bin, and a restore changes
  nothing about the account.
* **Enable** is forest-wide and cannot be undone. It is sent to the domain naming master. It needs Enterprise
  Administrator rights, which the agent on a controller does not have by itself, so it normally works only with the
  organization's Active Directory account.
