import type { VmRow } from "../types";

/**
 * What a VM's settings allow while it runs (ADR-0099 section 5.3, one entry per field of the Settings view). The console disables a field
 * that needs the VM off with `OFF_TEXT`; the script still tries and turns Hyper-V's invalid-state answer into `vm_must_be_off`, so this table
 * is the page's help, never the only check.
 *
 *  - `live`   changes while the VM runs;
 *  - `off`    needs the VM off;
 *  - `maybe`  Hyper-V allows it in some cases (a supported guest, a change in one direction): the field stays enabled and says which.
 */
export type Live = "live" | "off" | "maybe";

export interface LiveRule {
  live: Live;
  /** What a `maybe` field says beside itself. */
  hint?: string;
}

export const OFF_TEXT = "Turn the VM off to change this";

export const LIVE_RULES = {
  // Name, notes, automatic start action and delay, checkpoint type, automatic checkpoints: yes.
  "general.name": { live: "live" },
  "general.notes": { live: "live" },
  "general.autoStartAction": { live: "live" },
  "general.autoStartDelay": { live: "live" },
  "general.checkpointType": { live: "live" },
  "general.autoCheckpoints": { live: "live" },
  // Automatic stop action: off only. (Smart paging and checkpoint locations are off only too; they are not built yet.)
  "general.autoStopAction": { live: "off" },
  // Processor count, migration compatibility, nested virtualization: off only. Reserve, limit, weight: yes.
  "processor.count": { live: "off" },
  "processor.compatibility": { live: "off" },
  "processor.nested": { live: "off" },
  "processor.reserve": { live: "live" },
  "processor.maximum": { live: "live" },
  "processor.weight": { live: "live" },
  // Dynamic memory on or off: off only. Static startup: yes on supported guests, else off.
  "memory.dynamic": { live: "off" },
  "memory.startup": { live: "maybe", hint: "Only a guest that supports it takes a new size while it runs." },
  // Dynamic minimum (lower only), maximum (higher only), buffer, weight: yes.
  "memory.minimum": { live: "maybe", hint: "While it runs the minimum can only be lowered." },
  "memory.maximum": { live: "maybe", hint: "While it runs the maximum can only be raised." },
  "memory.buffer": { live: "live" },
  "memory.priority": { live: "live" },
  // Secure Boot, template, boot order, vTPM, configuration version: off only.
  "firmware.secureBoot": { live: "off" },
  "firmware.template": { live: "off" },
  "firmware.bootOrder": { live: "off" },
  "security.tpm": { live: "off" },
  "security.version": { live: "off" },
  // Integration services, metering: yes.
  "integration.service": { live: "live" },
  "metering.mode": { live: "live" },
} as const satisfies Record<string, LiveRule>;

export type LiveField = keyof typeof LIVE_RULES;

/** Whether the VM is stopped for good: a field that "needs the VM off" is open for a VM in this state only. */
export const isOff = (vm: Pick<VmRow, "state">) => vm.state === "off";

/** The sentence that disables a field, or null when it can be changed now. */
export function offReason(field: LiveField, vm: Pick<VmRow, "state">): string | null {
  return LIVE_RULES[field].live === "off" && !isOff(vm) ? OFF_TEXT : null;
}

/** What a field that Hyper-V allows in some cases says while the VM runs, or null. */
export function maybeHint(field: LiveField, vm: Pick<VmRow, "state">): string | null {
  const rule: LiveRule = LIVE_RULES[field];
  return rule.live === "maybe" && !isOff(vm) ? (rule.hint ?? null) : null;
}
