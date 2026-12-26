# Active Directory

The **Directory** view of a domain controller's page
([ADR-0075](../architecture/adr/0075-active-directory.md)).

## Organizational units

Choose a unit in the tree to see its description, what is inside it and which
group policies are linked to it. With permission to manage the directory you can
create, rename, move, edit and delete units
([ADR-0128](../architecture/adr/0128-organizational-units.md)).

* **Delete** works only on an empty unit. Move or delete what is inside first.
* **Protect from accidental deletion** is on for new units. To delete or move a
  protected unit, tick the box in the dialog that turns protection off. After a
  move it is turned on again.
* Built-in containers and **Domain Controllers** are never changed. A unit that
  holds a domain controller or a privileged account is not moved.
* Renaming or moving a unit changes its path. Update scripts, synchronization
  tools and application settings that name it.
* Group policy links are changed in Group Policy, not here.
