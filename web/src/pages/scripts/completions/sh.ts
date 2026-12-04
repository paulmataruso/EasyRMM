import { BASH_COMPLETIONS } from "./bash";
import { snippet, type CompletionItem } from "./types";

/** Bash words that POSIX sh does not define, so sh scripts are not led into them. */
const BASH_ONLY = new Set([
  "shopt", "mapfile", "declare", "typeset", "local", "let", "pushd", "popd", "dirs", "source", "select", "function", "disown", "history",
  "$BASHPID", "$BASH_VERSION", "$BASH_SOURCE", "$FUNCNAME", "$PIPESTATUS", "$RANDOM", "$SECONDS", "$GROUPS", "$HOSTTYPE", "$OSTYPE", "$MACHTYPE", "$REPLY", "$HOSTNAME", "$EUID",
  "shebang", "strict", "forc",
]);

const SNIPPETS: CompletionItem[] = [
  snippet("shebang", "sh shebang line", "#!/bin/sh"),
  snippet("strict", "strict mode", "set -eu"),
];

/** The bash list without bash-only words, with sh's own shebang and strict mode. */
export const SH_COMPLETIONS: CompletionItem[] = [...BASH_COMPLETIONS.filter((c) => !BASH_ONLY.has(c.label)), ...SNIPPETS];
