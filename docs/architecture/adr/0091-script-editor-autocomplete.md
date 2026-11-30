# ADR-0091: Script editor autocomplete

* Status: Accepted (decided in review, 2026-11-28). Implemented.

## Context

The script editor on the script form is a plain `<textarea>`. Writers get no
help with cmdlet names, variables or common structures. The owner asked for
completion in the style of IntelliSense.

## Decision

* **The editor stays a textarea.** The brief named CodeMirror 6, but that was
  conditional on the editor needing replacing, and replacing it was rejected
  in review. The form's tests and its live checks (the size count, the
  self-patching warning, the unsaved-changes guard) read and drive a real
  textarea, and a script is plain text capped at 64 KiB. CodeMirror 6 would
  add about five packages and a contenteditable that jsdom cannot drive,
  for no gain in completion. If syntax highlighting is wanted later, that
  is the point to move to CodeMirror, and the completion data and
  `suggest`/`expand` here carry over unchanged.
* **Completions are client-side and bundled.** No request to the server. Word
  lists live in `web/src/pages/scripts/completions/`: `powershell.ts` (shared
  by PowerShell 5.1 and 7), `bash.ts` (shared by bash and sh) and `cmd.ts`.
  Python has none. Each list holds 200 to 500 items, which a test enforces.
* **Three kinds of item.** *Command*: cmdlets, parameters, keywords and
  operators for PowerShell; commands and builtins for Bash; commands for cmd.
  *Variable*: `$env:` entries, `$PSVersionTable`, `$LASTEXITCODE` and the like;
  `$HOME`, `$PATH`, `$1`, `$?` and the like; `%TEMP%`, `%ERRORLEVEL%` and the
  like. *Snippet*: if/else, for, foreach, while, switch, try/catch, function and
  a few shell idioms, with `$0` marking where the caret lands and later lines
  taking the indent of the line they land on. Each item has a label, a type, a
  short detail and, for snippets, the insert text.
* **Behavior.** Typing opens the list from two characters, matching the start
  of the word case-insensitively (the word is the run of characters the shell
  allows in a name, so `$env:` and `-Recurse` work). Ctrl+Space opens it from
  any point. Arrow keys move, Tab accepts, Escape closes without leaving the
  dialog, a click accepts, and leaving the field closes. Tab keeps moving
  focus while the list is closed, so keyboard users are not trapped. Enter
  keeps inserting a newline. The list shows an icon per type, the label and the
  detail, as a listbox tied to the textarea by `aria-controls` and
  `aria-activedescendant`. Snippets sort before commands of the same name.
* The list opens under the field, not at the caret, since a textarea gives no
  caret coordinates.

## Consequences

* No new dependency and no change to the stored script or the API.
* The lists are static and will date. They are curated, not generated, and
  anything missing is typed in full as before.
* Completion is by prefix only: no fuzzy match, no parameter hints for the
  cmdlet being typed, no local variables from the script.
