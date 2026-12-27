import { describe, expect, it } from "vitest";
import { HYPERV_AREAS } from "./areas";
import { CHECKPOINT_NODE_ACTIONS } from "./checkpoints/nodeActions";
import { HYPERV_REFUSALS } from "./refusals";
import { HYPERV_SECTIONS } from "./sections";
import { SETTINGS_CARDS } from "./settings/cards";
import { VM_ACTIONS, VM_TOOLBAR, VM_VIEWS } from "./vmRegistry";

function dupes(keys: string[]): string[] {
  return keys.filter((k, i) => keys.indexOf(k) !== i);
}

// The registries are what the seven work packages of wave 1 fill from their own folders. They must stay free of two packages that
// claim the same key, and the slots must list what the areas give.
describe("the work packages' registries", () => {
  it("lists every area once", () => {
    expect(new Set(HYPERV_AREAS).size).toBe(HYPERV_AREAS.length);
    expect(HYPERV_AREAS).toHaveLength(10);
  });

  it("has no key used twice", () => {
    expect(dupes(HYPERV_SECTIONS.map((s) => s.id))).toEqual([]);
    expect(dupes(VM_ACTIONS.map((a) => a.key))).toEqual([]);
    expect(dupes(VM_TOOLBAR.map((a) => a.key))).toEqual([]);
    expect(dupes(VM_VIEWS.map((v) => v.id))).toEqual([]);
    expect(dupes(SETTINGS_CARDS.map((c) => c.id))).toEqual([]);
    expect(dupes(CHECKPOINT_NODE_ACTIONS.map((a) => a.key))).toEqual([]);
  });

  it("carries what the areas add", () => {
    for (const a of HYPERV_AREAS) {
      for (const s of a.sections) expect(HYPERV_SECTIONS).toContain(s);
      for (const x of a.vmActions) expect(VM_ACTIONS).toContain(x);
      for (const x of a.toolbar) expect(VM_TOOLBAR).toContain(x);
      for (const x of a.views) expect(VM_VIEWS).toContain(x);
    }
  });

  it("keeps the foundation's refusal texts", () => {
    expect(HYPERV_REFUSALS.module_missing).toBeTruthy();
    expect(HYPERV_REFUSALS.runner_unavailable).toBeTruthy();
  });
});
