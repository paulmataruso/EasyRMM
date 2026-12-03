// A line diff of two texts, computed in the browser (ADR-0066, "Pages": history shows what changed between two revisions).

export type DiffLine = { kind: "same" | "added" | "removed"; text: string };

/** The longest common subsequence of lines, so unchanged lines stay in place and the rest is added or removed. */
export function diffLines(before: string, after: string): DiffLine[] {
  const a = before === "" ? [] : before.split("\n");
  const b = after === "" ? [] : after.split("\n");
  // A page is at most 256 KiB, but a quadratic table is not wanted for a long one: trim what both ends share first.
  let start = 0;
  while (start < a.length && start < b.length && a[start] === b[start]) start++;
  let endA = a.length;
  let endB = b.length;
  while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) {
    endA--;
    endB--;
  }
  const mid = middle(a.slice(start, endA), b.slice(start, endB));
  return [
    ...a.slice(0, start).map((text): DiffLine => ({ kind: "same", text })),
    ...mid,
    ...a.slice(endA).map((text): DiffLine => ({ kind: "same", text })),
  ];
}

function middle(a: string[], b: string[]): DiffLine[] {
  // Past this size the table would be too big: show the whole of one text replaced by the other.
  if (a.length * b.length > 4_000_000) return [...a.map((text): DiffLine => ({ kind: "removed", text })), ...b.map((text): DiffLine => ({ kind: "added", text }))];
  const lcs: number[][] = Array.from({ length: a.length + 1 }, () => new Array<number>(b.length + 1).fill(0));
  for (let i = a.length - 1; i >= 0; i--) {
    for (let j = b.length - 1; j >= 0; j--) {
      lcs[i]![j] = a[i] === b[j] ? lcs[i + 1]![j + 1]! + 1 : Math.max(lcs[i + 1]![j]!, lcs[i]![j + 1]!);
    }
  }
  const out: DiffLine[] = [];
  let i = 0;
  let j = 0;
  while (i < a.length && j < b.length) {
    if (a[i] === b[j]) {
      out.push({ kind: "same", text: a[i]! });
      i++;
      j++;
    } else if (lcs[i + 1]![j]! >= lcs[i]![j + 1]!) {
      out.push({ kind: "removed", text: a[i++]! });
    } else {
      out.push({ kind: "added", text: b[j++]! });
    }
  }
  while (i < a.length) out.push({ kind: "removed", text: a[i++]! });
  while (j < b.length) out.push({ kind: "added", text: b[j++]! });
  return out;
}
