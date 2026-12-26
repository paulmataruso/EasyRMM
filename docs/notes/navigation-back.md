# Where Back goes

Rules. The URL alone says what is shown: section, chosen row, tab, open record. Going somewhere adds a history entry.
Refining (search, filter, sort, page) replaces the entry. Dialogs add none and close with the page. After a save on a new
or edit form the form's entry is gone; after a delete the record's entry becomes the list. Breadcrumbs and in-page back
links go to the parent. The sidebar's Back goes up one level; the browser's Back goes to the entry before.

Each line is: from, then where the browser's Back goes.

## Main menu and sidebar

- A section opened from the main menu: the page you were on before.
- A tree row, "All ...", "Shared library" or "Waiting for approval": the view before the row was chosen.
- The row already chosen: no new entry.
- Sidebar Back from a page or chosen row in a section: the section's own list. Browser Back then returns.
- Sidebar Back from a section's own list, or from any part of Settings or Quick Assist: the Dashboard and the main menu.
- Sidebar tree filter: not in the URL, no entry.

## Devices

- All devices narrowed by the tree: the list before.
- Search, status and the other filter boxes, sort, paging: the page before the list (no step for each change).
- A device's page: the list or page it was opened from.
- A device section (Hardware, Software, Patches and the rest): the section before.
- Patches view and its policy view, SSH view, event logs (computer or collected, overview or search), WinUtil tab: the view before.
- Registry key: the key before. The 32 or 64 bit view and the value filter: no entry.
- Hyper-V section, an open virtual machine and its views: the one before.
- DNS zone, DHCP scope and its tabs, Shares and Print and certificate authority tabs: the one before.
- Group Policy tabs, the GPO being edited and the tree node in its editor: the one before. Unsaved staged settings are lost on leaving the editor.
- Documentation page on a device: see Docs. A packet capture: the list of captures.
- A remote session: the device's page (its own back arrow goes there too).
- Add devices, Waiting for approval (and its Rejected tab): the page before.
- A device after it is removed: not returned to; its entry became the list.

## Organizations

- An organization, site or group page: the page it was opened from.
- A section in its left list (Contacts, Assets and the rest): the section before. Moving to another section drops that section's filters.
- A compliance assessment and its parts, and the fix queue's History: the one before.
- New organization or new site dialog: closes with the page; after creating, Back does not reopen it.
- A deleted organization, site or group: its entry became the parent's page.

## Docs (documentation pages, at organizations, sites and devices)

- An open page: the list of pages.
- A new page's form: the list. After saving, the new page is in its place, so Back is the list.
- An edit form: the page. After Save or Cancel the form's entry is gone.
- A deleted page: its entry became the list.

## Scripts and Scheduled

- A computer chosen in Scripts (its Run a script card and history): the view before.
- Card search and category, library filters: no step.
- A script's page: the library or wherever it was opened from.
- New script, Duplicate, Edit: the page it was opened from. After Save or Cancel the form's entry is gone.
- A deleted script: the library.
- Scheduled, list or calendar: the one before.

## Jobs

- Jobs narrowed by the tree: the list before. Kind, status and scope boxes: no step.
- A job: the list or page it was opened from. A run: its job, or the script history that linked to it.
- A device or site link on a run: the run.

## Alerts and help requests

- Alerts narrowed by the tree: the list before. Filters and paging: no step.
- An alert's card: the page under it (the card is linkable, so it keeps its own entry, unlike other dialogs).
- A help request's dialog: closes with the page.

## Patching

- A tab (Overview, Devices, Updates, Jobs and the rest): the tab before.
- A computer's patching page, an update's page: the page before. Their breadcrumbs go to Patching.
- A job's dialog, filters, paging: no step.

## Logging

- A view (Overview, Search, Live, Applications): the view before.
- A search and its filters: no step.

## Settings, Quick Assist, Software, Reports, Automations

- A Settings part: the part before. Patching's views and an open tag, a TacticalRMM import and its steps: the one before.
- A user's page: the page before. After deleting the user: the users list.
- A Quick Assist view: the view before.
- A Software tab, a report: the one before. Report filters: no step.
- A workflow or its history, an opened execution: the one before.
