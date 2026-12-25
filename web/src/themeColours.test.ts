import { describe, expect, it } from "vitest";
import css from "./index.css?raw";

// A colour class that names something the theme does not define, such as
// border-border or bg-surface-2, makes no CSS: the border falls back to the
// text colour and the background to none. This keeps every colour class that
// starts with one of the theme's names on a colour the theme defines.

const sources = import.meta.glob(["./**/*.{ts,tsx}", "!./**/*.test.{ts,tsx}"], {
  query: "?raw",
  import: "default",
  eager: true,
}) as Record<string, string>;

const defined = new Set([...css.matchAll(/--color-([a-z0-9-]+):/g)].map((m) => m[1] ?? ""));

// The first word of the theme's colours, and of names borrowed from other kits.
const roots = new Set([
  ...[...defined].map((n) => n.split("-")[0]),
  "border",
  "background",
  "foreground",
  "primary",
  "secondary",
  "card",
  "popover",
  "input",
  "destructive",
]);

const utility =
  /(?<![\w-])(?:[a-z-]+:)*(?:bg|border(?:-[trblxyse])?|divide|ring|ring-offset|outline|text|fill|stroke|from|via|to|placeholder|caret|decoration|shadow|accent)-([a-z][a-z0-9-]*)(?:\/\d+)?(?![\w-])/g;

describe("theme colour classes", () => {
  it("name only colours the theme defines", () => {
    const unknown: string[] = [];
    for (const [file, text] of Object.entries(sources)) {
      text.split("\n").forEach((line, i) => {
        for (const m of line.matchAll(utility)) {
          const name = m[1] ?? "";
          // Tailwind's own palette, such as neutral-600.
          if (/-\d{2,3}$/.test(name)) continue;
          if (roots.has(name.split("-")[0]) && !defined.has(name)) unknown.push(`${file}:${i + 1} ${m[0]}`);
        }
      });
    }
    expect(unknown).toEqual([]);
  });
});
