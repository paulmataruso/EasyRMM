export type CompletionType = "command" | "variable" | "snippet" | "local";

export interface CompletionItem {
  /** What the dropdown shows and what the typed text is matched against. */
  label: string;
  type: CompletionType;
  /** A short description. */
  detail: string;
  /** What replaces the typed word. Defaults to the label. `$0` marks where the caret lands. */
  insertText?: string;
}

/** Builds a list from `label|detail` pairs so the data files stay compact. */
export function items(type: CompletionType, pairs: readonly string[]): CompletionItem[] {
  return pairs.map((p) => {
    const i = p.indexOf("|");
    return { label: p.slice(0, i), type, detail: p.slice(i + 1) };
  });
}

export function snippet(label: string, detail: string, insertText: string): CompletionItem {
  return { label, type: "snippet", detail, insertText };
}
