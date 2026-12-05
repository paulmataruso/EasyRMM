import type { Tone } from "../../../../../components/ui";

/** An enum name in snake case as a sentence: "running_critical" is "Running, critical". */
export function enumText(name: string): string {
  if (!name) return "—";
  const critical = name.endsWith("_critical");
  const base = (critical ? name.slice(0, -"_critical".length) : name).replace(/_/g, " ");
  const text = base.charAt(0).toUpperCase() + base.slice(1);
  return critical ? `${text}, critical` : text;
}

/** The colour of a VM's state: running is good, a critical state needs someone, the rest is plain. */
export function stateTone(state: string): Tone {
  if (state.endsWith("_critical")) return "danger";
  if (state === "running") return "ok";
  if (["starting", "stopping", "saving", "pausing", "resuming", "resetting", "fast_saving"].includes(state)) return "info";
  if (state === "paused" || state === "saved" || state === "fast_saved") return "warn";
  return "neutral";
}

/** What a VM has not finished doing, when it says so. */
export function vmNote(vm: { incomplete: boolean; busy: boolean; clustered: boolean }): string | null {
  if (vm.incomplete) return "Incomplete: creation was interrupted";
  if (vm.busy) return "Hyper-V is working on it";
  if (vm.clustered) return "Clustered: managed in Failover Cluster Manager";
  return null;
}

/** The states a list can be narrowed to. */
export const STATE_FILTERS: { value: string; label: string }[] = [
  { value: "all", label: "All states" },
  { value: "running", label: "Running" },
  { value: "off", label: "Off" },
  { value: "saved", label: "Saved" },
  { value: "paused", label: "Paused" },
  { value: "other", label: "Other" },
];
