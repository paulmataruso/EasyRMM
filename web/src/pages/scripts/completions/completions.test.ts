import { describe, expect, it } from "vitest";
import { COMPLETIONS, completeOnTab, expand, suggest } from ".";
import { indentEdit } from "./indent";

const LISTS = { powershell: COMPLETIONS.powershell, bash: COMPLETIONS.bash, sh: COMPLETIONS.sh, cmd: COMPLETIONS.cmd, python3: COMPLETIONS.python3 };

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

  it("lists on demand from an empty word", () => {
    expect(suggest("cmd", "", 0, true).items.length).toBeGreaterThan(0);
  });

  it("completes Python builtins, modules and module members", () => {
    expect(suggest("python3", "pri", 3).items.map((c) => c.label)).toContain("print");
    expect(suggest("python3", "import subpro", 12).items.map((c) => c.label)).toContain("subprocess");
    const members = suggest("python3", "os.path.jo", 10).items.map((c) => c.label);
    expect(members).toContain("os.path.join");
    expect(suggest("python3", "json.", 5).items.map((c) => c.label)).toEqual(expect.arrayContaining(["json.loads", "json.dumps"]));
    expect(suggest("python3", "if __na", 7).items.map((c) => c.label)).toContain("__name__");
  });

  it("offers the script's arguments and run ids in each language's syntax", () => {
    const has = (shell: "powershell" | "pwsh" | "cmd" | "bash" | "sh" | "python3", text: string, label: string) =>
      expect(suggest(shell, text, text.length).items.map((c) => c.label)).toContain(label);
    has("powershell", "$env:EASYRMM_J", "$env:EASYRMM_JOB_ID");
    has("pwsh", "$env:EASYRMM_R", "$env:EASYRMM_RUN_ID");
    has("powershell", "$args", "$args[0]");
    has("cmd", "%EASYRMM_J", "%EASYRMM_JOB_ID%");
    has("cmd", "%~", "%~1");
    has("bash", "$EASYRMM_R", "$EASYRMM_RUN_ID");
    has("sh", "$EASYRMM_J", "$EASYRMM_JOB_ID");
    has("python3", "sys.ar", "sys.argv[1:]");
    has("python3", "os.env", "os.environ[\"EASYRMM_JOB_ID\"]");
  });

  it("keeps bash-only constructs out of sh", () => {
    const sh = COMPLETIONS.sh.map((c) => c.label);
    for (const w of ["shopt", "mapfile", "declare", "local", "source", "$RANDOM", "$BASH_VERSION", "$PIPESTATUS"]) expect(sh).not.toContain(w);
    expect(COMPLETIONS.bash.map((c) => c.label)).toEqual(expect.arrayContaining(["shopt", "$RANDOM"]));
    for (const c of COMPLETIONS.sh) expect(c.insertText ?? "").not.toMatch(/\[\[|\(\(/);
    expect(COMPLETIONS.sh.find((c) => c.label === "shebang")?.insertText).toBe("#!/bin/sh");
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

describe("completeOnTab", () => {
  it("inserts a single match", () => {
    const r = completeOnTab("bash", "systemc", 7);
    expect(r.kind).toBe("one");
    expect(r.kind === "one" && r.item.label).toBe("systemctl");
  });

  it("extends to the start several matches share", () => {
    const r = completeOnTab("powershell", "Get-Wind", 8);
    expect(r).toMatchObject({ kind: "prefix", from: 0 });
    expect(r.kind === "prefix" && r.text.length).toBeGreaterThan(8);
  });

  it("opens the list when the matches share nothing more", () => {
    const r = completeOnTab("python3", "os.", 3);
    expect(r.kind).toBe("list");
    expect(r.kind === "list" && r.suggestions.items.length).toBeGreaterThan(1);
  });

  it("has nothing to complete after a space, at the start of a line or when nothing matches", () => {
    expect(completeOnTab("bash", "ls ", 3).kind).toBe("none");
    expect(completeOnTab("bash", "a\n", 2).kind).toBe("none");
    expect(completeOnTab("bash", "zzzzqq", 6).kind).toBe("none");
  });
});

describe("indentEdit", () => {
  it("inserts four spaces at a caret", () => {
    expect(indentEdit("ab", 1, 1, false)).toEqual({ value: "a    b", start: 5, end: 5 });
  });

  it("indents and outdents every selected line", () => {
    const text = "one\ntwo\nthree";
    const inn = indentEdit(text, 0, 7, false);
    expect(inn.value).toBe("    one\n    two\nthree");
    expect(inn.end).toBe(15);
    const out = indentEdit(inn.value, 0, inn.end, true);
    expect(out.value).toBe(text);
  });

  it("outdents the caret line, by up to four spaces or a tab, and never goes past the line start", () => {
    expect(indentEdit("      x", 7, 7, true).value).toBe("  x");
    expect(indentEdit("a\n  b", 5, 5, true)).toMatchObject({ value: "a\nb", start: 3 });
    expect(indentEdit("\tx", 2, 2, true).value).toBe("x");
    expect(indentEdit("x", 1, 1, true).value).toBe("x");
  });

  it("leaves out a line that the selection only touches at its start", () => {
    expect(indentEdit("a\nb", 0, 2, false).value).toBe("    a\nb");
  });
});

describe("names from the script itself", () => {
  const labels = (shell: Parameters<typeof suggest>[0], text: string) => suggest(shell, text, text.length).items.map((c) => c.label);

  it("completes PowerShell variables and functions", () => {
    const body = "$diskTotal = 1\nfunction Get-DiskReport { }\n";
    expect(labels("powershell", body + "$disk")).toContain("$diskTotal");
    expect(labels("pwsh", body + "Get-DiskR")).toContain("Get-DiskReport");
  });

  it("completes bash and sh assignments, ${name}, functions and the function keyword", () => {
    const body = "backup_dir=/tmp\nexport LOGFILE=x\ncleanup() { :; }\nfunction rotate_logs { :; }\n";
    for (const sh of ["bash", "sh"] as const) {
      expect(labels(sh, body + "backup")).toContain("backup_dir");
      expect(labels(sh, body + "$backup")).toContain("$backup_dir");
      expect(labels(sh, body + "${LOG")).toContain("${LOGFILE}");
      expect(labels(sh, body + "clean")).toContain("cleanup");
      expect(labels(sh, body + "rotate_")).toContain("rotate_logs");
    }
  });

  it("completes cmd variables and labels", () => {
    const body = "set BACKUPDIR=C:\\x\nset /a count=1\n:cleanup_step\n";
    expect(labels("cmd", body + "%BACKU")).toContain("%BACKUPDIR%");
    expect(labels("cmd", body + "goto clean")).toContain("cleanup_step");
    expect(labels("cmd", body + "clean")).toContain("cleanup_step");
    expect(labels("cmd", body + "coun")).toContain("count");
  });

  it("completes Python defs, classes, assignments and imports", () => {
    const body = "class DiskReport:\n    pass\ndef collect_disks():\n    pass\ntotal_bytes: int = 0\n";
    expect(labels("python3", body + "Disk")).toContain("DiskReport");
    expect(labels("python3", body + "collect_")).toContain("collect_disks");
    expect(labels("python3", body + "total_")).toContain("total_bytes");
    expect(labels("python3", "import numpy as npy\nnp")).toContain("npy");
    expect(labels("python3", "from os import getcwd as where\nwh")).toContain("where");
  });

  it("never suggests the word being typed, and ranks names before the word lists", () => {
    expect(labels("bash", "zzname=1\nzzn")).toContain("zzname");
    expect(labels("bash", "zzn")).toEqual([]);
    expect(labels("powershell", "$zq")).toEqual([]);
    const items = suggest("python3", "printer_count = 1\npr", 20).items;
    expect(items[0]?.label).toBe("printer_count");
    expect(items[0]?.type).toBe("local");
    expect(items.map((c) => c.label)).toContain("print");
  });

  it("leaves a name the word list has to the list", () => {
    const items = suggest("powershell", "$PSVersionTable\n$PS", 19).items;
    expect(items.filter((c) => c.label === "$PSVersionTable")).toHaveLength(1);
  });
});
