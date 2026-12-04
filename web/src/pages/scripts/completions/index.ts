import type { Shell } from "../../../api/types";
import { BASH_COMPLETIONS } from "./bash";
import { CMD_COMPLETIONS } from "./cmd";
import { POWERSHELL_COMPLETIONS } from "./powershell";
import { PYTHON_COMPLETIONS } from "./python";
import { SH_COMPLETIONS } from "./sh";
import { scriptNames } from "./names";
import type { CompletionItem, CompletionType } from "./types";

export type { CompletionItem, CompletionType } from "./types";

/** Every completion is client-side and bundled, with no request to the server. */
export const COMPLETIONS: Record<Shell, CompletionItem[]> = {
  powershell: POWERSHELL_COMPLETIONS,
  pwsh: POWERSHELL_COMPLETIONS,
  cmd: CMD_COMPLETIONS,
  bash: BASH_COMPLETIONS,
  sh: SH_COMPLETIONS,
  python3: PYTHON_COMPLETIONS,
};

/** The characters that can be part of the word being typed. */
const WORD: Record<Shell, RegExp> = {
  powershell: /[$\w:\-{}]*$/,
  pwsh: /[$\w:\-{}]*$/,
  bash: /[${\w\-.]*$/,
  sh: /[${\w\-.]*$/,
  cmd: /[%\w\-~.]*$/,
  python3: /[\w.]*$/,
};

const RANK: Record<CompletionType, number> = { snippet: 0, local: 1, command: 2, variable: 3 };
const MAX_RESULTS = 50;
/** Typing opens the list from this many characters; Ctrl+Space opens it from none. */
export const MIN_TYPED = 2;

export interface Suggestions {
  /** Where the typed word starts. */
  from: number;
  items: CompletionItem[];
}

/** Every completion that starts with the word, best first: the word lists and the script's own names. */
function matches(shell: Shell, text: string, word: string, from: number): CompletionItem[] {
  const needle = word.toLowerCase();
  const list = COMPLETIONS[shell];
  const known = new Set(list.map((c) => c.label.toLowerCase()));
  return [...list, ...scriptNames(shell, text, from, from + word.length, known)]
    .filter((c) => c.label.toLowerCase().startsWith(needle) && c.label.length > word.length)
    .sort((a, b) => RANK[a.type] - RANK[b.type] || a.label.length - b.label.length || a.label.localeCompare(b.label));
}

function wordBefore(shell: Shell, text: string, caret: number) {
  const word = WORD[shell].exec(text.slice(0, caret))?.[0] ?? "";
  return { word, from: caret - word.length };
}

/** The completions for the word that ends at `caret`, or none. */
export function suggest(shell: Shell, text: string, caret: number, explicit = false): Suggestions {
  const { word, from } = wordBefore(shell, text, caret);
  if (word.length < (explicit ? 0 : MIN_TYPED)) return { from, items: [] };
  return { from, items: matches(shell, text, word, from).slice(0, MAX_RESULTS) };
}

/** What Tab does on the word before the caret. */
export type TabResult =
  | { kind: "none" }
  /** One match: insert it. */
  | { kind: "one"; from: number; item: CompletionItem }
  /** Several matches that share more than the typed word: write the shared start. */
  | { kind: "prefix"; from: number; text: string }
  /** Several matches with nothing more in common: show them. */
  | { kind: "list"; suggestions: Suggestions };

/** Tab as a shell or an IDE does it; `none` when there is no partial word or nothing starts with it. */
export function completeOnTab(shell: Shell, text: string, caret: number): TabResult {
  const { word, from } = wordBefore(shell, text, caret);
  if (word === "") return { kind: "none" };
  const found = matches(shell, text, word, from);
  const first = found[0];
  if (!first) return { kind: "none" };
  if (found.length === 1) return { kind: "one", from, item: first };
  let shared = first.label;
  for (const c of found) {
    let i = 0;
    while (i < shared.length && i < c.label.length && shared[i]?.toLowerCase() === c.label[i]?.toLowerCase()) i++;
    shared = shared.slice(0, i);
  }
  if (shared.length > word.length) return { kind: "prefix", from, text: shared };
  return { kind: "list", suggestions: { from, items: found.slice(0, MAX_RESULTS) } };
}

/**
 * The text to insert and where the caret lands in it. Snippets mark the caret
 * with `$0`, and their later lines take the indent of the line they land on.
 */
export function expand(item: CompletionItem, lineIndent: string): { text: string; caret: number } {
  if (item.type !== "snippet") {
    const text = item.insertText ?? item.label;
    return { text, caret: text.length };
  }
  const raw = (item.insertText ?? item.label).split("\n").join("\n" + lineIndent);
  const at = raw.indexOf("$0");
  if (at < 0) return { text: raw, caret: raw.length };
  return { text: raw.slice(0, at) + raw.slice(at + 2), caret: at };
}
