# feat/share-folder-picker

## What changed (for the changelog)
- "Share a folder" has a **Browse…** button next to "Folder on this computer". It opens a folder picker like Windows'
  "Browse For Folder": the computer, its disks, a tree whose folders are read when opened, folder and disk icons, the
  chosen folder highlighted, its path at the bottom, OK and Cancel. Keys: Up/Down move, Right opens or steps in, Left
  closes or steps out, Home/End jump, Enter picks (or opens a folder that cannot be picked). The field stays editable by hand.
- The picker will not let you pick a drive root, the Windows folder or SYSVOL (the same refusals as the share form).
- One shared browser: `web/src/pages/devices/modules/FileBrowserDialog.tsx`. It takes the read action as a parameter
  (`file_shares.folder_browse`, `hyperv.host_browse`) and has a `file` mode (folder tree plus the files of the
  selected folder, filtered by extension) for Hyper-V's .iso/.vhdx picks. The old
  `hyperv/browse/FileBrowserDialog.tsx` and the `HvBrowse` type are deleted.
- New read `file_shares.folder_browse` (folders only, needs `shares.manage`, kept 15 minutes). It lists fixed disks, or
  one folder's sub-folders (up to 500, sorted). It never lists, and refuses to open, anything under Windows, Program
  Files, Program Files (x86), System Volume Information, the recycle bin, SYSVOL, or an EasyRMM/EasyPatch folder; it
  skips links (reparse points) and hidden or system folders; refuses short (8.3) names. Server check
  (`UnsafeBrowsePath`) and script check agree.

## Proven where
- Real machine, read only: the generated script run on the test DC 172.16.0.73 (via `work/run_on.py`, staged in
  `C:\Windows\Temp\EasyRMM-sfp-proof`, removed). `{}` listed `C:\`; `C:\` listed PerfLogs, RMMProbe,
  StorageReports, Users (no Windows, Program Files; ProgramData is hidden); `C:\Users` listed Administrator and Public;
  `C:\Windows`, `C:\Program Files`, `C:\PROGRA~1` refused `protected_path`; `C:\Nope` gave `path_not_found`.
- Go tests (`browse_test.go`): `UnsafeBrowsePath` table, agreement with `unsafePath`, catalog entry (read, shares.manage,
  short keep), script is read only and keeps its guards, parameter and refusal cases, result decode. Pins updated.
- Vitest: `FileBrowserDialog.test.tsx` (expand, choose, double-click, leaf folders, keyboard, refused pick, read error,
  file mode with extension filter, default-folder shortcut) and a `roles2.test.tsx` case for the Browse… button end to end.
- Windows CI (AST check, command check, Windows script test) on the pushed branch: see the report.

## Decided in review
- "New folder" is left out: the shares module has no action that creates a folder, and a new write path is out of scope.
- The new read follows the shares module's own conventions (plain script + `#@library common` + SHA pins updated with
  `go test -run TestPins -update`), not Hyper-V's `gen.sh`/`src/*.body`, because the plan said the code wins and
  `_common.ps1` was left untouched (so no other script's pin changed).
- The read needs `shares.manage`, not `shares.view` (it names the computer's folders; only people who may create a share
  need it). `TestCatalogLint` has one exemption for it.
- The result keeps Hyper-V's shape (path, parent, volumes, defaults, items, truncated) so one component reads both;
  `defaults` is always empty for shares.
- Double-click opens/closes a node (as in Windows); Enter picks.
- Failure texts come from the script's own message (or the shared `failureText` table).

## Not done / notes
- Hyper-V had no caller of its old `FileBrowserDialog` on main (it was unused), so nothing of Hyper-V switched; file mode
  is proven by tests only. The next Hyper-V dialog that needs a path can call the shared one with `hyperv.host_browse`.
  Its script returns files with the Hyper-V extensions and `defaults` shortcuts, which the shared browser shows.
- Reparse-point walk covers each segment of the target; a junction in the middle is refused.
- No Windows-in-browser run of the picker against a real console was done (the owner's host is off limits).
