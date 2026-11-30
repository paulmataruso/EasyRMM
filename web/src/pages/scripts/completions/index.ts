import type { Shell } from "../../../api/types";
import { BASH_COMPLETIONS } from "./bash";
import { CMD_COMPLETIONS } from "./cmd";
import { POWERSHELL_COMPLETIONS } from "./powershell";
import type { CompletionItem, CompletionType } from "./types";

export type { CompletionItem, CompletionType } from "./types";

/** Every completion is client-side and bundled; python3 has none. */
export const COMPLETIONS: Record<Shell, CompletionItem[]> = {
  powershell: POWERSHELL_COMPLETIONS,
  pwsh: POWERSHELL_COMPLETIONS,
  cmd: CMD_COMPLETIONS,
  bash: BASH_COMPLETIONS,
  sh: BASH_COMPLETIONS,
  python3: [],
};

/** The characters that can be part of the word being typed. */
const WORD: Record<Shell, RegExp> = {
  powershell: /[$\w:\-{}]*$/,
  pwsh: /[$\w:\-{}]*$/,
  bash: /[$\w\-.]*$/,
  sh: /[$\w\-.]*$/,
  cmd: /[%\w\-~.]*$/,
  python3: /$/,
};

const RANK: Record<CompletionType, number> = { snippet: 0, command: 1, variable: 2 };
const MAX_RESULTS = 50;
/** Typing opens the list from this many characters; Ctrl+Space opens it from none. */
export const MIN_TYPED = 2;

export interface Suggestions {
  /** Where the typed word starts. */
  from: number;
  items: CompletionItem[];
}

/** The completions for the word that ends at `caret`, or none. */
export function suggest(shell: Shell, text: string, caret: number, explicit = false): Suggestions {
  const word = WORD[shell].exec(text.slice(0, caret))?.[0] ?? "";
  const from = caret - word.length;
  if (word.length < (explicit ? 0 : MIN_TYPED)) return { from, items: [] };
  const needle = word.toLowerCase();
  const found = COMPLETIONS[shell]
    .filter((c) => c.label.toLowerCase().startsWith(needle) && c.label.length > word.length)
    .sort((a, b) => RANK[a.type] - RANK[b.type] || a.label.length - b.label.length || a.label.localeCompare(b.label));
  return { from, items: found.slice(0, MAX_RESULTS) };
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
