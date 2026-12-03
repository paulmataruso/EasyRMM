// Words for the hardware health beyond disks (ADR-0065, slices 2 to 5): memory modules, batteries, hardware errors,
// temperatures, fans and RAID arrays. States are the disks' (diskHealthText.ts); this adds the reasons of these sections
// and the readings in words. The server's rules are server/internal/hardware/items.go.
import type { FactState, HardwareItem, HardwareKind } from "../../api/types";
import { formatDateTime } from "../../lib/format";
import { reasonText } from "./diskHealthText";

/** Why a section or a reading is not a reading, in words that follow "Unsupported: " or "Unavailable: ". */
const HW_REASONS: Record<string, string> = {
  no_battery: "this computer has no battery",
  no_edac: "the kernel shows no memory error counters (no ECC memory, or no driver for it)",
  no_driver: "it needs a kernel driver that EasyRMM does not install",
  no_sensors: "the system shows no sensors of this kind",
  no_smbios: "the firmware's SMBIOS table could not be read",
  container: "the agent runs in a container and cannot reach the host's hardware",
  virtual_machine: "a virtual machine has no hardware of its own to read",
  not_exposed: "the operating system does not show this",
  not_kept: "the hardware or its firmware keeps no such record",
  not_valid: "no valid value now",
};

/** A reason in words: these sections' own wording first, else the disks'. */
export function hwReasonText(code: string | undefined): string {
  if (!code) return "";
  return Object.hasOwn(HW_REASONS, code) ? (HW_REASONS[code] as string) : reasonText(code);
}

/** The items of one kind: the kind's own row, and the things in it. */
export function ofKind(items: HardwareItem[], kind: HardwareKind): { section: HardwareItem | undefined; things: HardwareItem[] } {
  const mine = items.filter((i) => i.kind === kind);
  return { section: mine.find((i) => i.key === ""), things: mine.filter((i) => i.key !== "") };
}

/** Whether a section was read, so that its things are real: a section is reported once read; a judged row (the WHEA
 * events) was read when it has its counts, and is unsupported, unavailable or unknown with a reason when not. */
export const wasRead = (section: HardwareItem | undefined): boolean =>
  section !== undefined && (section.state === "reported" || (section.reason === "" && !["unsupported", "unavailable", "unknown"].includes(section.state)));

/** A numeric fact of an item: its value when it was read, else its state and reason. */
export type FactReading = { state: "read"; value: number } | { state: Exclude<FactState, "reported" | "healthy" | "warning" | "failing">; reason: string };

export function factOf(facts: Record<string, unknown>, name: string): FactReading | null {
  const f = facts[name];
  if (f === null || typeof f !== "object") return null;
  const o = f as { state?: unknown; value?: unknown; reason?: unknown };
  if (o.state === "read" && typeof o.value === "number") return { state: "read", value: o.value };
  if (o.state === "unknown" || o.state === "unsupported" || o.state === "unavailable") return { state: o.state, reason: String(o.reason ?? "") };
  return { state: "unknown", reason: "invalid_report" };
}

/** A fact's value with a unit, or why there is none: "412", "Not counted", "Unknown". */
export function factText(f: FactReading | null, unit = "", unsupported = "Not kept"): string {
  if (!f) return "—";
  if (f.state === "read") return `${f.value.toLocaleString()}${unit}`;
  if (f.state === "unsupported") return unsupported;
  return f.state === "unknown" ? "Unknown" : "Unavailable";
}

/** A hover text for a fact that was not read. */
export function factWhy(f: FactReading | null): string | undefined {
  return f && f.state !== "read" ? hwReasonText(f.reason) || undefined : undefined;
}

/** A size in megabytes: "16 GB", "512 MB". */
export function memorySize(mb: number): string {
  if (!mb) return "—";
  return mb >= 1024 ? `${mb % 1024 === 0 ? mb / 1024 : (mb / 1024).toFixed(1)} GB` : `${mb} MB`;
}

/** A battery capacity in its unit: "41,040 mWh". */
export function capacityText(f: FactReading | null, unit: unknown): string {
  if (!f || f.state !== "read") return factText(f);
  return `${f.value.toLocaleString()} ${typeof unit === "string" ? unit : ""}`.trim();
}

const STATUS_WORDS: Record<string, string> = { charging: "Charging", discharging: "On battery", full: "Full", idle: "Plugged in", unknown: "Unknown" };

export function batteryStatusText(status: unknown): string {
  return typeof status === "string" && Object.hasOwn(STATUS_WORDS, status) ? (STATUS_WORDS[status] as string) : "Unknown";
}

const ACTIONS: Record<string, string> = {
  idle: "Idle",
  check: "Checking",
  resync: "Resyncing",
  recover: "Rebuilding",
  repair: "Repairing",
  reshape: "Reshaping",
};

/** What a RAID array is doing, with its progress: "Rebuilding, 5% done". */
export function arrayActionText(facts: Record<string, unknown>): string {
  const action = typeof facts.action === "string" ? facts.action : "";
  const progress = typeof facts.progress === "number" ? facts.progress : -1;
  const word = ACTIONS[action] ?? (action || "Unknown");
  return progress >= 0 && action !== "idle" ? `${word}, ${progress}% done` : word;
}

/** A WHEA latest event, in words: "Event 19, 1 Dec 08:00". */
export function latestEventText(facts: Record<string, unknown>): string | null {
  if (typeof facts.latestAt !== "string") return null;
  const id = typeof facts.latestId === "number" && facts.latestId > 0 ? `Event ${facts.latestId}, ` : "";
  return `${id}${formatDateTime(facts.latestAt)}`;
}

/** "3 corrected, 1 uncorrected". */
export function counterText(facts: Record<string, unknown>): string {
  const ce = factOf(facts, "corrected");
  const ue = factOf(facts, "uncorrected");
  return `${factText(ce)} corrected, ${factText(ue)} uncorrected`;
}
