/** One level of indentation, in every language. */
export const INDENT = "    ";

export interface Edit {
  value: string;
  start: number;
  end: number;
}

/**
 * Tab and Shift+Tab on the text between `start` and `end`. A caret with Tab
 * inserts one level; Shift+Tab, or a selection, works on every line it
 * touches.
 */
export function indentEdit(value: string, start: number, end: number, outdent: boolean): Edit {
  if (!outdent && start === end) {
    return { value: value.slice(0, start) + INDENT + value.slice(end), start: start + INDENT.length, end: start + INDENT.length };
  }
  const lineStart = value.lastIndexOf("\n", start - 1) + 1;
  // A selection that ends at the start of a line does not take that line.
  const stop = end > start && value[end - 1] === "\n" ? end - 1 : end;
  const lines = value.slice(lineStart, stop).split("\n");
  let first = 0;
  const changed = lines.map((ln, i) => {
    const cut = outdent ? (ln.startsWith(INDENT) ? INDENT : (/^ {1,3}|^\t/.exec(ln)?.[0] ?? "")) : "";
    const next = outdent ? ln.slice(cut.length) : INDENT + ln;
    if (i === 0) first = next.length - ln.length;
    return next;
  });
  const text = changed.join("\n");
  const delta = text.length - (stop - lineStart);
  return {
    value: value.slice(0, lineStart) + text + value.slice(stop),
    start: Math.max(lineStart, start + first),
    end: end + delta,
  };
}
