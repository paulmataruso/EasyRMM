import { describe, expect, it } from "vitest";
import { LIVE_RULES, OFF_TEXT, maybeHint, offReason, type LiveField } from "./liveRules";

// ADR-0099 section 5.3, "What changes while the VM runs", row by row: each setting of the table and the field of the Settings view it is.
const TABLE: { setting: string; fields: LiveField[]; live: "live" | "off" | "maybe" }[] = [
  { setting: "Name, notes, automatic start action and delay, checkpoint type, automatic checkpoints", live: "live", fields: ["general.name", "general.notes", "general.autoStartAction", "general.autoStartDelay", "general.checkpointType", "general.autoCheckpoints"] },
  { setting: "Automatic stop action (smart paging and checkpoint locations are not built yet)", live: "off", fields: ["general.autoStopAction"] },
  { setting: "Processor count, migration compatibility, nested virtualization", live: "off", fields: ["processor.count", "processor.compatibility", "processor.nested"] },
  { setting: "Processor reserve, limit, weight", live: "live", fields: ["processor.reserve", "processor.maximum", "processor.weight"] },
  { setting: "Dynamic memory on or off", live: "off", fields: ["memory.dynamic"] },
  { setting: "Static startup memory", live: "maybe", fields: ["memory.startup"] },
  { setting: "Dynamic minimum (lower only), maximum (higher only), buffer, weight", live: "maybe", fields: ["memory.minimum", "memory.maximum"] },
  { setting: "Dynamic buffer and weight", live: "live", fields: ["memory.buffer", "memory.priority"] },
  { setting: "Secure Boot, template, boot order, vTPM, configuration version", live: "off", fields: ["firmware.secureBoot", "firmware.template", "firmware.bootOrder", "security.tpm", "security.version"] },
  { setting: "Integration services, metering", live: "live", fields: ["integration.service", "metering.mode"] },
];

describe("the live rules match ADR-0099 section 5.3", () => {
  it("has a rule for every field of the table, and no field the table does not name", () => {
    const named = TABLE.flatMap((r) => r.fields).sort();
    expect(Object.keys(LIVE_RULES).sort()).toEqual(named);
    expect(new Set(named).size).toBe(named.length);
  });

  for (const row of TABLE) {
    it(`${row.setting}: ${row.live}`, () => {
      for (const f of row.fields) expect(LIVE_RULES[f].live).toBe(row.live);
    });
  }

  it("disables an off-only field of a VM that is not off, and no other", () => {
    for (const f of Object.keys(LIVE_RULES) as LiveField[]) {
      expect(offReason(f, { state: "off" })).toBeNull();
      for (const state of ["running", "paused", "saved", "starting"]) {
        expect(offReason(f, { state })).toBe(LIVE_RULES[f].live === "off" ? OFF_TEXT : null);
      }
    }
    expect(OFF_TEXT).toBe("Turn the VM off to change this");
  });

  it("explains a field Hyper-V allows in some cases, only while the VM runs", () => {
    expect(maybeHint("memory.minimum", { state: "running" })).toMatch(/lowered/);
    expect(maybeHint("memory.maximum", { state: "running" })).toMatch(/raised/);
    expect(maybeHint("memory.startup", { state: "running" })).toMatch(/supports/);
    expect(maybeHint("memory.minimum", { state: "off" })).toBeNull();
    expect(maybeHint("memory.buffer", { state: "running" })).toBeNull();
  });
});
