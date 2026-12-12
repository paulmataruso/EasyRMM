import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { TextField, TextareaField } from "../../../../../components/ui";
import type { VmDetail } from "../types";
import { ChoiceField, NumberField, toInt } from "./fields";
import { FormCard } from "./FormCard";
import { offReason } from "./liveRules";

const START: readonly (readonly [string, string])[] = [
  ["nothing", "Do nothing"],
  ["start_if_running", "Start it if it was running"],
  ["start", "Always start it"],
];
const STOP: readonly (readonly [string, string])[] = [
  ["save", "Save its state"],
  ["turn_off", "Turn it off"],
  ["shut_down", "Shut down the guest"],
];
const CHECKPOINTS: readonly (readonly [string, string])[] = [
  ["disabled", "Off"],
  ["production", "Production"],
  ["production_only", "Production only"],
  ["standard", "Standard"],
];
const AUTO: readonly (readonly [string, string])[] = [
  ["", "Leave as it is"],
  ["on", "Take them"],
  ["off", "Do not take them"],
];

interface Draft {
  name: string;
  notes: string;
  start: string;
  delay: string;
  stop: string;
  checkpoint: string;
  auto: string;
}

const from = (vm: VmDetail): Draft => ({
  name: vm.name, notes: vm.notes, start: vm.autoStartAction, delay: String(vm.autoStartDelay), stop: vm.autoStopAction, checkpoint: vm.checkpointType, auto: "",
});

/** The name, the notes, what the VM does when the host starts and stops, and its checkpoints. */
export function GeneralCard({ device, vm, blocked }: { device: Device; vm: VmDetail; blocked: string | null }) {
  const [edit, setEdit] = useState<Partial<Draft>>({});
  const base = from(vm);
  const d: Draft = { ...base, ...edit };
  const set = (k: keyof Draft) => (v: string) => setEdit((e) => ({ ...e, [k]: v }));
  const delay = toInt(d.delay);

  const changes: Record<string, unknown> = {};
  if (d.name.trim() !== base.name && d.name.trim() !== "") changes.newName = d.name.trim();
  if (d.notes !== base.notes) changes.notes = d.notes;
  if (d.start !== base.start) changes.autoStartAction = d.start;
  if (delay !== null && d.delay !== base.delay) changes.autoStartDelay = delay;
  if (d.stop !== base.stop && offReason("general.autoStopAction", vm) === null) changes.autoStopAction = d.stop;
  if (d.checkpoint !== base.checkpoint) changes.checkpointType = d.checkpoint;
  if (d.auto !== "") changes.autoCheckpoints = d.auto === "on";

  let invalid: string | null = null;
  if (d.name.trim() === "") invalid = "The name cannot be empty.";
  else if (delay === null || delay < 0 || delay > 86400) invalid = "The start delay is a whole number of seconds, 0 to 86400.";

  return (
    <FormCard device={device} vm={vm} title="General" action="hyperv.vm_set_general" what="the general settings" changes={changes} invalid={invalid} blocked={blocked} onSaved={() => setEdit({})}>
      <div className="grid gap-4 sm:grid-cols-2">
        <TextField label="Name" value={d.name} maxLength={100} disabled={blocked !== null} onChange={(e) => set("name")(e.target.value)} />
        <ChoiceField label="Checkpoints" field="general.checkpointType" vm={vm} value={d.checkpoint} onChange={set("checkpoint")} blocked={blocked} options={CHECKPOINTS} />
        <ChoiceField label="When the host starts" field="general.autoStartAction" vm={vm} value={d.start} onChange={set("start")} blocked={blocked} options={START} />
        <NumberField label="Wait before starting" unit="seconds" field="general.autoStartDelay" vm={vm} value={d.delay} onChange={set("delay")} blocked={blocked} min={0} max={86400} />
        <ChoiceField label="When the host stops" field="general.autoStopAction" vm={vm} value={d.stop} onChange={set("stop")} blocked={blocked} options={STOP} />
        <ChoiceField label="Automatic checkpoints" field="general.autoCheckpoints" vm={vm} value={d.auto} onChange={set("auto")} blocked={blocked} options={AUTO} />
      </div>
      <TextareaField label="Notes" value={d.notes} maxLength={4000} rows={3} disabled={blocked !== null} onChange={(e) => set("notes")(e.target.value)} />
    </FormCard>
  );
}
