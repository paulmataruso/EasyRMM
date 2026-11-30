import { describe, expect, it } from "vitest";
import { COMPLETIONS, expand, suggest } from ".";

const LISTS = { powershell: COMPLETIONS.powershell, bash: COMPLETIONS.bash, cmd: COMPLETIONS.cmd };

describe.each(Object.entries(LISTS))("%s completions", (_name, list) => {
  it("has a reasonable number of items, within 200 to 500", () => {
    expect(list.length).toBeGreaterThanOrEqual(200);
    expect(list.length).toBeLessThanOrEqual(500);
  });

  it("has no duplicate label within a type", () => {
    const keys = list.map((c) => `${c.type}:${c.label.toLowerCase()}`);
    expect(keys.filter((k, i) => keys.indexOf(k) !== i)).toEqual([]);
  });

  it("gives every item a label, a known type and a detail", () => {
    for (const c of list) {
      expect(c.label.trim()).toBe(c.label);
      expect(c.label).not.toBe("");
      expect(["command", "variable", "snippet"]).toContain(c.type);
      expect(c.detail.trim()).not.toBe("");
    }
  });

  it("has commands, variables and snippets, and only snippets carry insert text", () => {
    for (const t of ["command", "variable", "snippet"]) expect(list.some((c) => c.type === t)).toBe(true);
    for (const c of list) expect(c.insertText !== undefined).toBe(c.type === "snippet");
  });
});

describe("suggest", () => {
  it("offers PowerShell cmdlets, case-insensitively, once two characters are typed", () => {
    const s = suggest("powershell", "get-proc", 8);
    expect(s.from).toBe(0);
    expect(s.items.map((c) => c.label)).toContain("Get-Process");
    expect(suggest("powershell", "G", 1).items).toEqual([]);
  });

  it("completes variables from the dollar sign", () => {
    expect(suggest("powershell", "$env:COMP", 9).items[0]?.label).toBe("$env:COMPUTERNAME");
    expect(suggest("bash", "echo $HO", 8).items.map((c) => c.label)).toEqual(["$HOME", "$HOSTNAME", "$HOSTTYPE"]);
  });

  it("completes only the word before the caret", () => {
    expect(suggest("bash", "systemctl rest", 14).from).toBe(10);
  });

  it("lists on demand from an empty word, and has nothing for python3", () => {
    expect(suggest("cmd", "", 0, true).items.length).toBeGreaterThan(0);
    expect(suggest("python3", "pri", 3, true).items).toEqual([]);
  });

  it("puts a snippet before a command of the same name", () => {
    expect(suggest("bash", "if", 2).items[0]?.type).toBe("snippet");
  });
});

describe("expand", () => {
  it("places the caret at the marker and indents later lines", () => {
    const item = COMPLETIONS.powershell.find((c) => c.label === "if" && c.type === "snippet")!;
    const e = expand(item, "  ");
    expect(e.text).toBe("if () {\n      \n  }");
    expect(e.caret).toBe(4);
  });

  it("inserts a plain command as is", () => {
    expect(expand({ label: "$HOME", type: "variable", detail: "" }, "")).toEqual({ text: "$HOME", caret: 5 });
  });
});
