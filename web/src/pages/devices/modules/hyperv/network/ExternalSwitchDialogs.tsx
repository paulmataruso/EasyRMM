import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, SelectField, TextField } from "../../../../../components/ui";
import { ActionDialog, FormDialog } from "../../roles/kit";
import { SWITCH_NOTES_MAX, nameProblem, type HvAdapter, type HvSwitch } from "./switches";
import { useNetworkChange } from "./useNetworkChange";

/** The windows the host holds before it puts an external switch change back unless it is kept: 3 to 5 minutes. The server and the host refuse any other. */
export const WINDOWS: { seconds: number; label: string }[] = [
  { seconds: 180, label: "3 minutes" },
  { seconds: 240, label: "4 minutes" },
  { seconds: 300, label: "5 minutes" },
];

/** What every external switch change says first: it is on trial, and the host puts it back by itself. */
function Trial({ minutes }: { minutes: string }) {
  return (
    <Alert tone="warn" title="The change goes back by itself">
      This computer arms a way back before it touches the switch. If you do not keep the change within {minutes}, or this computer stops answering, it puts the switch back as it was. You
      keep it from the banner at the top of this tab once you have checked that this computer still answers.
    </Alert>
  );
}

function WindowField({ value, onChange }: { value: number; onChange: (n: number) => void }) {
  return (
    <SelectField label="Time to keep it" value={String(value)} onChange={(e) => onChange(Number(e.target.value))} hint="The computer holds this time; nothing here can lengthen it.">
      {WINDOWS.map((w) => (
        <option key={w.seconds} value={w.seconds}>{w.label}</option>
      ))}
    </SelectField>
  );
}

/** A physical adapter a switch already holds is not offered: the host refuses it, and says so before it changes anything. */
function freeAdapters(adapters: HvAdapter[], switches: HvSwitch[], except?: HvSwitch): HvAdapter[] {
  const held = new Set(switches.filter((s) => s.type === "external" && s.id !== except?.id).map((s) => s.boundAdapter));
  return adapters.filter((a) => !held.has(a.description));
}

function AdapterField({ adapters, value, onChange, hint, required = false }: { adapters: HvAdapter[]; value: string; onChange: (id: string) => void; hint?: string; required?: boolean }) {
  return (
    <SelectField label="Network adapter" value={value} onChange={(e) => onChange(e.target.value)} hint={hint} required={required}>
      <option value="">Pick a network adapter</option>
      {adapters.map((a) => (
        <option key={a.id} value={a.id}>{a.name} ({a.description}{a.linkState === "up" ? "" : ", no link"})</option>
      ))}
    </SelectField>
  );
}

/**
 * Make an external switch on a spare network adapter. The host refuses an adapter in a team, a VLAN or DHCP address on it, an adapter this
 * computer reaches EasyRMM over, and a cluster node, before it starts; then it arms its way back and makes the switch.
 */
export function CreateExternalSwitchDialog({
  device,
  adapters,
  switches,
  onClose,
}: {
  device: Device;
  adapters: HvAdapter[];
  switches: HvSwitch[];
  onClose: () => void;
}) {
  const change = useNetworkChange(device.id);
  const [opId] = useState(() => crypto.randomUUID());
  const [name, setName] = useState("");
  const [adapterId, setAdapterId] = useState("");
  const [notes, setNotes] = useState("");
  const [seconds, setSeconds] = useState(180);
  const problem = name === "" ? null : nameProblem(name);
  const free = freeAdapters(adapters, switches);
  return (
    <FormDialog
      title="Create an external virtual switch"
      label="Create and start the timer"
      device={device}
      change={change}
      onClose={onClose}
      valid={name !== "" && problem === null && adapterId !== "" && notes.length <= SWITCH_NOTES_MAX}
      build={() => ({
        action: "hyperv.switch_external_create",
        params: { name, adapterId, opId, windowSeconds: seconds, ...(notes.trim() ? { notes: notes.trim() } : {}) },
        confirmed: true,
        subject: name,
      })}
    >
      <Trial minutes={`${seconds / 60} minutes`} />
      <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} error={problem ?? undefined} autoComplete="off" required />
      <AdapterField
        adapters={free}
        value={adapterId}
        onChange={setAdapterId}
        required
        hint="Use a spare adapter. This computer must not reach EasyRMM over it, and it must not be in a team or on a VLAN."
      />
      <TextField label="Notes" value={notes} onChange={(e) => setNotes(e.target.value)} maxLength={SWITCH_NOTES_MAX} autoComplete="off" />
      <WindowField value={seconds} onChange={setSeconds} />
    </FormDialog>
  );
}

/**
 * Change an external switch (a new name, notes or adapter, or let go of its adapter), or bind a private or internal switch to an adapter.
 * `sw.type` decides which: an external switch can also be changed to a private or an internal one.
 */
export function ChangeExternalSwitchDialog({
  device,
  sw,
  adapters,
  switches,
  onClose,
}: {
  device: Device;
  sw: HvSwitch;
  adapters: HvAdapter[];
  switches: HvSwitch[];
  onClose: () => void;
}) {
  const change = useNetworkChange(device.id);
  const [opId] = useState(() => crypto.randomUUID());
  const isExternal = sw.type === "external";
  const [name, setName] = useState(sw.name);
  const [notes, setNotes] = useState(sw.notes);
  const [to, setTo] = useState<"external" | "internal" | "private">("external");
  const [adapterId, setAdapterId] = useState("");
  const [seconds, setSeconds] = useState(180);
  const renamed = name !== sw.name;
  const notesChanged = notes.trim() !== sw.notes;
  const problem = renamed ? nameProblem(name) : null;
  const free = freeAdapters(adapters, switches, sw);
  // An adapter is bound when the switch becomes (or stays) external and one is picked; the switch lets go of it when it becomes private or internal.
  const binds = to === "external" && adapterId !== "";
  const letsGo = isExternal && to !== "external";
  const valid = (renamed || notesChanged || binds || letsGo) && problem === null && notes.length <= SWITCH_NOTES_MAX && (isExternal || binds);
  return (
    <FormDialog
      title={isExternal ? `Change ${sw.name}` : `Bind ${sw.name} to a network adapter`}
      label="Change and start the timer"
      device={device}
      change={change}
      onClose={onClose}
      valid={valid}
      build={() => ({
        action: "hyperv.switch_external_set",
        params: {
          switchId: sw.id,
          switchName: sw.name,
          opId,
          windowSeconds: seconds,
          ...(renamed ? { newName: name } : {}),
          ...(notesChanged ? { notes: notes.trim() } : {}),
          ...(binds ? { adapterId } : {}),
          ...(letsGo ? { switchType: to } : {}),
        },
        confirmed: true,
        subject: sw.name,
      })}
    >
      <Trial minutes={`${seconds / 60} minutes`} />
      {!isExternal && (
        <Alert tone="info">
          This switch becomes an external one: the virtual machines on it reach the network through the adapter you pick, and this computer shares it.
        </Alert>
      )}
      <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} error={problem ?? undefined} autoComplete="off" />
      {isExternal && (
        <SelectField label="Type" value={to} onChange={(e) => setTo(e.target.value as "external" | "internal" | "private")}>
          <option value="external">External (keep a network adapter)</option>
          <option value="internal">Internal (let go of the adapter)</option>
          <option value="private">Private (let go of the adapter)</option>
        </SelectField>
      )}
      {to === "external" && (
        <AdapterField
          adapters={free}
          value={adapterId}
          onChange={setAdapterId}
          required={!isExternal}
          hint={isExternal ? `It is on ${sw.boundAdapter || "an adapter"} now. Leave this blank to keep it there.` : "Use a spare adapter."}
        />
      )}
      <TextField label="Notes" value={notes} onChange={(e) => setNotes(e.target.value)} maxLength={SWITCH_NOTES_MAX} autoComplete="off" />
      <WindowField value={seconds} onChange={setSeconds} />
    </FormDialog>
  );
}

/** Remove an external switch nothing uses. The host makes it again, on the same adapter, unless the removal is kept. */
export function RemoveExternalSwitchDialog({ device, sw, onClose }: { device: Device; sw: HvSwitch; onClose: () => void }) {
  const change = useNetworkChange(device.id);
  const [opId] = useState(() => crypto.randomUUID());
  const [seconds, setSeconds] = useState(180);
  return (
    <ActionDialog
      title={`Remove ${sw.name}?`}
      label="Remove and start the timer"
      danger
      device={device}
      change={change}
      onClose={onClose}
      op={{ action: "hyperv.switch_external_remove", params: { switchId: sw.id, switchName: sw.name, opId, windowSeconds: seconds }, confirmed: true, subject: sw.name }}
    >
      <div className="flex flex-col gap-3">
        <Trial minutes={`${seconds / 60} minutes`} />
        <p className="text-sm">
          No virtual machine uses this switch. Removing it frees {sw.boundAdapter || "its network adapter"}, and this computer loses the adapter it shares on the switch.
        </p>
        <WindowField value={seconds} onChange={setSeconds} />
      </div>
    </ActionDialog>
  );
}
