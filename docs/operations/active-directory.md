# Active Directory

The **Directory** tab of a domain controller ([ADR-0075](../architecture/adr/0075-active-directory.md)).

## Recycle Bin

The **Recycle Bin** section ([ADR-0127](../architecture/adr/0127-ad-recycle-bin.md)) shows whether the directory's Recycle Bin is on.

**Turning it on** applies to the whole forest and can never be undone. It needs the permission to manage the directory, the
second factor and the forest's name typed. Windows asks for an Enterprise Administrator, so set the organization's Active
Directory account to one, or the change is refused as not allowed. The forest functional level must be Windows Server 2008 R2
or later. Only objects deleted after it is on can be restored.

**Restoring.** Deleted users, groups, computers, organizational units and other objects are listed newest first, with where
they were and when they were deleted. A deleted object is kept for the directory's deleted-object lifetime (usually 180 days).
Restore puts it back where it was, or in another organizational unit you pick, with its group memberships.

- If the unit it was in is deleted too, restore that unit first, or choose another. Restoring a unit does not restore what was
  inside it.
- A restore is refused while a live account has the same sign-in name, or an object there has the same name.
- Accounts that were in a privileged group, domain controllers and managed service accounts are not restored from the console.
  A service account needs the extra confirmation.
