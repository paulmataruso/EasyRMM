import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, SelectField, TextField } from "../../../../../components/ui";
import { ActionDialog, FormDialog } from "../../roles/kit";
import { SWITCH_KIND_TEXT, SWITCH_NOTES_MAX, nameProblem, type HvSwitch } from "./switches";
import { useNetworkChange } from "./useNetworkChange";

/** Make a private or an internal switch. An External one is the next release's: it can cut the host off its own network. */
export function CreateSwitchDialog({ device, clusterNode, onClose }: { device: Device; clusterNode: boolean; onClose: () => void }) {
  const change = useNetworkChange(device.id);
  const [name, setName] = useState("");
  const [kind, setKind] = useState("private");
  const [notes, setNotes] = useState("");
  const problem = name === "" ? null : nameProblem(name);
  return (
    <FormDialog
      title="Create a virtual switch"
      label="Create"
      device={device}
      change={change}
      onClose={onClose}
      valid={name !== "" && problem === null && notes.length <= SWITCH_NOTES_MAX}
      build={() => ({
        action: "hyperv.switch_create",
        params: { name, switchType: kind, ...(notes.trim() ? { notes: notes.trim() } : {}) },
        confirmed: false,
      })}
    >
      <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} error={problem ?? undefined} autoComplete="off" required />
      <SelectField label="Type" value={kind} onChange={(e) => setKind(e.target.value)} hint={SWITCH_KIND_TEXT[kind]}>
        <option value="private">Private</option>
        <option value="internal">Internal</option>
      </SelectField>
      <TextField label="Notes" value={notes} onChange={(e) => setNotes(e.target.value)} maxLength={SWITCH_NOTES_MAX} autoComplete="off" />
      {clusterNode && (
        <Alert tone="info">This computer is a cluster node. Make a switch with the same name on every node, or a clustered virtual machine cannot move.</Alert>
      )}
    </FormDialog>
  );
}

/** Rename a switch, change its notes, or change a private switch to an internal one and back. */
export function ChangeSwitchDialog({ device, sw, onClose }: { device: Device; sw: HvSwitch; onClose: () => void }) {
  const change = useNetworkChange(device.id);
  const [name, setName] = useState(sw.name);
  const [kind, setKind] = useState(sw.type);
  const [notes, setNotes] = useState(sw.notes);
  const problem = name === sw.name ? null : nameProblem(name);
  const renamed = name !== sw.name;
  const notesChanged = notes.trim() !== sw.notes;
  const kindChanged = kind !== sw.type;
  return (
    <FormDialog
      title={`Change ${sw.name}`}
      label="Save"
      device={device}
      change={change}
      onClose={onClose}
      valid={(renamed || notesChanged || kindChanged) && problem === null && notes.length <= SWITCH_NOTES_MAX}
      build={() => ({
        action: "hyperv.switch_set",
        params: {
          switchId: sw.id,
          switchName: sw.name,
          ...(renamed ? { newName: name } : {}),
          ...(notesChanged ? { notes: notes.trim() } : {}),
          ...(kindChanged ? { switchType: kind } : {}),
        },
        confirmed: true,
        subject: sw.name,
      })}
    >
      <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} error={problem ?? undefined} autoComplete="off" />
      <SelectField label="Type" value={kind} onChange={(e) => setKind(e.target.value)} hint={SWITCH_KIND_TEXT[kind]}>
        <option value="private">Private</option>
        <option value="internal">Internal</option>
      </SelectField>
      <TextField label="Notes" value={notes} onChange={(e) => setNotes(e.target.value)} maxLength={SWITCH_NOTES_MAX} autoComplete="off" />
      {kindChanged && (
        <Alert tone="info">
          {kind === "private" ? "This computer can no longer talk to the virtual machines on this switch." : "This computer gets an adapter on this switch and can talk to the virtual machines on it."}
        </Alert>
      )}
    </FormDialog>
  );
}

/** Remove a switch nothing uses. A switch with virtual machines on it is not removed: the dialog says how many and what to do. */
export function RemoveSwitchDialog({ device, sw, onClose }: { device: Device; sw: HvSwitch; onClose: () => void }) {
  const change = useNetworkChange(device.id);
  if (sw.vmCount > 0) {
    const many = sw.vmCount === 1 ? "1 virtual machine has" : `${sw.vmCount} virtual machines have`;
    return (
      <Dialog open onClose={onClose} title={`${sw.name} is in use`} size="sm" footer={<Button variant="primary" onClick={onClose}>Close</Button>}>
        <p className="text-sm">
          {many} an adapter on this switch. Connect {sw.vmCount === 1 ? "it" : "them"} to another switch, or disconnect {sw.vmCount === 1 ? "it" : "them"}, then remove the switch.
        </p>
      </Dialog>
    );
  }
  return (
    <ActionDialog
      title={`Remove ${sw.name}?`}
      label="Remove"
      danger
      device={device}
      change={change}
      onClose={onClose}
      op={{ action: "hyperv.switch_remove", params: { switchId: sw.id, switchName: sw.name }, confirmed: true, subject: sw.name }}
    >
      No virtual machine uses this {sw.type} switch. Removing it also removes the host adapter an internal switch has. It cannot be undone.
    </ActionDialog>
  );
}
