# ADR-0128: Managing organizational units

* Status: Accepted (2026-12-26); built.
* Asked for by the owner (2026-12-26): the rest of Active Directory. The rules
  below are the writer's and the owner can overturn them.
* Builds on: [ADR-0075](0075-active-directory.md), which only browses the
  tree, and [ADR-0073](0073-windows-management-modules.md).

## Decision

Six actions of the Active Directory module, on a writable domain controller.
Each change needs `ad.manage` and takes the organization's directory account
like the other writes.

| Action | What it does | Tier |
| --- | --- | --- |
| `ou_get` | Description, protection, what is inside (by kind, and in total), linked group policies, blocked inheritance | read (`ad.view`) |
| `ou_create` | Create one under the domain or another unit; protected from accidental deletion unless turned off | confirmed |
| `ou_rename` | Rename | confirmed |
| `ou_set` | Change the description; turn protection on or off | confirmed |
| `ou_move` | Move under the domain or another unit | destructive: confirmed, step-up |
| `ou_delete` | Delete an empty unit | destructive: confirmed, step-up |

Rules, all checked by the script on the controller:

* Only organizational units are changed. Built-in containers, the domain
  itself, system objects, and Domain Controllers with everything in it are
  refused, and nothing is created in or moved into Domain Controllers.
* A unit is not moved into itself or into one inside it.
* A unit that holds, at any depth, a domain controller or an account or group
  with `adminCount` set is not moved: a move changes which policies apply to
  them (the guard of ADR-0075 section 4, applied to a container).
* Only an empty unit is deleted; otherwise the refusal says how many objects
  are inside. There is no delete of a tree.
* A protected unit is deleted or moved only when the request says to turn
  protection off (`removeProtection`), which the dialog asks for with its own
  tick. After a move, and after a delete or move that failed, protection is
  turned back on; if that cannot be done the answer says so.

A unit is named by its distinguished name, as in `ou_tree`. New names are
letters, digits, spaces and `. _ -`, so that the name can be used afterwards.
Group policy links are shown and not changed here
([ADR-0083](0083-group-policy-management-and-editing.md)).

## Consequences

An existing unit whose name holds a character the console does not accept in a
distinguished name (for example `&`, parentheses or a comma) cannot be opened
or changed here. That limit is ADR-0075's and applies to the whole tree;
lifting it is a change to the framework's `dn` parameter.
