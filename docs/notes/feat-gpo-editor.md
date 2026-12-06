# feat/gpo-editor (package GE1): the tree-centred GPO editor

Base: origin/main (rc.23, cc7be159). Web only; no backend action, route or script changed.

## What changed (for the changelog)
- The Settings tab of Group Policy is now an editor laid out like the Group Policy Management Editor: a tree on the left
  (`ResizableNav` + `TreeNav`, store key `easyrmm.gpoedit.nav`), the settings of the chosen place on the right.
- "Edit" on a GPO row and in the GPO detail dialog opens it. Creating a GPO opens the editor on the new GPO.
- "Pop out" opens the editor in a window of its own at `/devices/:id/gpo/:gpoId/edit`, outside `AppLayout`
  (`gpoWindow.ts`, modelled on `sessionWindow.ts`; one named window per device and GPO).
- `Card` has `collapsible` and `defaultCollapsed`; the state is kept per `id` in `localStorage`; the title is a button with
  `aria-expanded` and a chevron. Every card of the GPO module uses it (domain, GPO list, link tree, WMI filters, backups,
  approvals and rules, modeling, the organization card, the chooser, the local policy's templates).
- Removed: `EditsPanel` (nine tabs), the stacked cards of `SettingsPanel`, the `SettingsTree` cards and the "This list is read-only"
  badge. `SettingsTree.tsx` became `SettingLines.tsx` (the read-only lines of an area); its search helper had no user left.

## The layout
- Tree: Computer Configuration and User Configuration, each with Policies (Software Settings, Windows Settings, Administrative
  Templates) and Preferences. Windows Settings holds Scripts, Security Settings (Account Policies: Password, Lockout, Kerberos;
  Local Policies: User Rights, Security Options; Restricted Groups, System Services, Registry, File System, Firewall with
  Connection Security Rules, Network List Manager, Wireless, Wired, Public Key, AppLocker, IP Security, Advanced Audit), Policy-based
  QoS, Name Resolution Policy. User side: Scripts (Logon/Logoff), Folder Redirection, Public Key, IE Maintenance.
- The ADMX category tree from the template store is merged under each Administrative Templates node. Two extra nodes sit
  below it: "Settings without a template" and "Registry policies and preferences" (the old `RegistryPanel`).
- A number beside a node is how many settings `gpo_report` shows for it (matched by the report's extension name or kind).
- Right pane: a list. Double-click or Enter opens the editor of a row (the existing dialogs). "New…" is one component
  (`NewButton`) used wherever Windows allows adding. Read-only nodes show the report's note once, then what the GPO holds there.
- Administrative Templates panes have an "All" / "Configured only" switch.
- Staged edits (audit policy and scripts, the only panes that collect before saving) report to a "Pending changes (n)" bar with
  Review and save / Discard. A pane with staged changes stays mounted (hidden) while another place is open.
- The typed-name guard, the reason and the approval request are unchanged: every edit still ends in `GpoChangeDialog`.

## Proven where
- vitest: tree keys, double-click and Enter, New… present or absent, read-only note once, pending bar, Default policy guard,
  detail dialog Edit, create-then-open, pop-out route without chrome, pop-out button and blocked window, collapsible cards.
  The old GPO tests keep their intent and now navigate through the tree. `tsc` clean; impeccable detect clean.
- Not run: Playwright e2e (needs the e2e server); `web/e2e/gpo1.spec.ts` was changed to open the tree editor. Not run on a real
  controller (no real-machine step in this package).

## Decided in review
- Staging: the existing flow only stages in the audit and scripts panes, so the bar covers those; nothing was invented for panes
  that save at once.
- A node with no editor in the console is shown with its reason, as GPME shows it (no node is hidden).
- Rows and buttons keep the name "Change" (existing tests and habit); "Edit" is the row action of the GPO list and detail.

## Not done
- GE0 merge and the Event Log node: `origin/fix/gpo-errors-eventlog` was not pushed when this was written. To finish: merge it, add a
  `{ t: "eventlog" }` view for a new "Event Log" node under Security Settings in `gpoTree.ts` (between Local Policies and
  Restricted Groups), render `EventLogSettings` for it in `GpoPanes.tsx`, add a test, and add the new failure codes it brings to
  `failureText` if GE0 did not.
- Mark counts are best effort: the report's extension names are matched by words, and Preferences and Advanced Audit have no mark.
