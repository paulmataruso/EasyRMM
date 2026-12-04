import type { Shell } from "../../../api/types";
import type { CompletionItem } from "./types";

type Found = { label: string; detail: string };

function each(text: string, re: RegExp): string[] {
  const out: string[] = [];
  for (const m of text.matchAll(re)) if (m[1]) out.push(m[1]);
  return out;
}

const variable = (label: string): Found => ({ label, detail: "Variable in this script" });
const func = (label: string): Found => ({ label, detail: "Function in this script" });

function powershell(text: string): Found[] {
  return [
    ...each(text, /\$([A-Za-z_]\w*)(?![\w:])/g).map((n) => variable(`$${n}`)),
    ...each(text, /^\s*(?:function|filter)\s+([\w-]+)/gim).map(func),
  ];
}

function posix(text: string): Found[] {
  const vars = each(text, /^[ \t]*(?:(?:export|local|readonly|declare(?:[ \t]+-\w+)*)[ \t]+)?([A-Za-z_]\w*)\+?=/gm);
  const funcs = [...each(text, /^[ \t]*(?:function[ \t]+)?([A-Za-z_][\w-]*)[ \t]*\(\)/gm), ...each(text, /^[ \t]*function[ \t]+([A-Za-z_][\w-]*)/gm)];
  return [...vars.flatMap((n) => [variable(n), variable(`$${n}`), variable(`\${${n}}`)]), ...funcs.map(func)];
}

function cmd(text: string): Found[] {
  const vars = each(text, /^[ \t]*set[ \t]+(?:\/[aApP][ \t]+)?"?([A-Za-z_]\w*)=/gim);
  const labels = each(text, /^[ \t]*:([A-Za-z_]\w*)/gm);
  return [...vars.flatMap((n) => [variable(n), variable(`%${n}%`)]), ...labels.map((n) => ({ label: n, detail: "Label in this script" }))];
}

function python(text: string): Found[] {
  const imports: string[] = [];
  for (const m of text.matchAll(/^[ \t]*import[ \t]+([^\n#]+)/gm)) {
    for (const part of (m[1] ?? "").split(",")) {
      const [mod, alias] = part.trim().split(/[ \t]+as[ \t]+/);
      imports.push(alias ?? mod ?? "");
    }
  }
  for (const m of text.matchAll(/^[ \t]*from[ \t]+[\w.]+[ \t]+import[ \t]+([^\n#]+)/gm)) {
    for (const part of (m[1] ?? "").replace(/[()]/g, "").split(",")) {
      const [name, alias] = part.trim().split(/[ \t]+as[ \t]+/);
      imports.push(alias ?? name ?? "");
    }
  }
  return [
    ...each(text, /^[ \t]*(?:async[ \t]+)?def[ \t]+(\w+)/gm).map(func),
    ...each(text, /^[ \t]*class[ \t]+(\w+)/gm).map((n) => ({ label: n, detail: "Class in this script" })),
    ...each(text, /^[ \t]*([A-Za-z_]\w*)[ \t]*(?::[^=\n]+)?=(?!=)/gm).map(variable),
    ...imports.filter((n) => /^[A-Za-z_][\w.]*$/.test(n)).map((n) => ({ label: n, detail: "Import in this script" })),
  ];
}

const FINDERS: Record<Shell, (text: string) => Found[]> = { powershell, pwsh: powershell, bash: posix, sh: posix, cmd, python3: python };

/**
 * The variables, functions, labels and imports the script already has. The word being typed (`from` to `caret`)
 * is blanked first, so it never suggests itself, and a name the shell's word list has is left to the list.
 */
export function scriptNames(shell: Shell, text: string, from: number, caret: number, known: ReadonlySet<string>): CompletionItem[] {
  const seen = new Set<string>();
  const items: CompletionItem[] = [];
  for (const f of FINDERS[shell](text.slice(0, from) + " ".repeat(caret - from) + text.slice(caret))) {
    const key = f.label.toLowerCase();
    if (seen.has(key) || known.has(key)) continue;
    seen.add(key);
    items.push({ label: f.label, type: "local", detail: f.detail });
  }
  return items;
}
