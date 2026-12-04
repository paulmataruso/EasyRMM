# Script editor: Tab completion for every language

## What changed (for the changelog)
- Tab in the script editor now completes like a shell or an IDE: one match is inserted, several extend to what they
  share or open the list, and with the list open it accepts the chosen item.
- With nothing to complete, Tab indents (4 spaces, every language) and Shift+Tab outdents the line or selection.
- Escape then Tab moves focus out of the editor (WCAG 2.1.2). A hint under the editor says so.
- Python 3 has completions: keywords, builtins, about 40 stdlib modules with their common members after `module.`,
  and snippets (`main`, `ifmain`, `try`, `withopen`, `subrun` and others).
- POSIX sh has its own list: the bash list without bash-only commands, variables and snippets, with its own shebang and strict mode.
- A script's inputs complete in each language's syntax. A script receives positional arguments (`$args`, `%1`, `$1`,
  `sys.argv`) and two environment variables, `EASYRMM_JOB_ID` and `EASYRMM_RUN_ID`; there are no named parameters.
- The editor now owns Tab and indent; the form page's own Tab handler was removed.

## Consistency
`ScriptEditor` is the only place a script body is typed. The run dialog and scheduled-task "Arguments" fields are not
script bodies and are unchanged.

## Proven
Vitest: `completions.test.ts` (lists, Tab results, indent maths) and `ScriptEditor.test.tsx` (keys); `tsc --noEmit`.
Playwright: `web/e2e/scripts-completion.spec.ts`.

## Not done
Completions are word lists: no local variables or function names from the script itself.
