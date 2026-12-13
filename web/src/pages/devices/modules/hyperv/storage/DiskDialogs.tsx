import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Button, SelectField, TextField } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { FileBrowserDialog } from "../../FileBrowserDialog";
import { useOffline } from "./offline";
import { RunDialog } from "./RunDialog";
import { UNITS, folderOf, joinPath, nameProblem, stemOf, toMiB, type DiskDialogProps, type Unit } from "./disks";

const BROWSE = "hyperv.host_browse";
const DISK_FILES = [".vhdx", ".vhd"];

/** A size: a number and a unit. The actions take whole mebibytes. */
function SizeField({ label, value, unit, onValue, onUnit, hint }: { label: string; value: string; unit: Unit; onValue: (v: string) => void; onUnit: (u: Unit) => void; hint?: string }) {
  return (
    <div className="flex items-end gap-2">
      <TextField label={label} hint={hint} inputMode="decimal" value={value} onChange={(e) => onValue(e.target.value)} className="flex-1" />
      <SelectField label="Unit" value={unit} onChange={(e) => onUnit(e.target.value as Unit)} className="w-24">
        {(Object.keys(UNITS) as Unit[]).map((u) => (
          <option key={u} value={u}>{u}</option>
        ))}
      </SelectField>
    </div>
  );
}

/** Shows a host path with a button to pick another one in the host's own folder browser. */
function PathPicker({ device, label, value, mode, extensions, empty, onPick }: { device: Device; label: string; value: string; mode: "file" | "folder"; extensions?: string[]; empty: string; onPick: (p: string) => void }) {
  const [open, setOpen] = useState(false);
  return (
    <div className="flex flex-col gap-1">
      <span className="text-sm font-medium text-fg">{label}</span>
      <div className="flex items-center gap-2">
        <code className="min-w-0 flex-1 break-all rounded-md border border-line bg-raised px-2 py-1.5 text-xs">{value || empty}</code>
        <Button size="sm" onClick={() => setOpen(true)}>{value ? "Change" : "Choose"}</Button>
      </div>
      {open && <FileBrowserDialog device={device} action={BROWSE} title={label} mode={mode} extensions={extensions} onPick={(p) => { onPick(p); setOpen(false); }} onClose={() => setOpen(false)} />}
    </div>
  );
}

/** The kind of file a new disk is: .vhdx (recommended) or .vhd. */
function FormatField({ value, onChange }: { value: ".vhdx" | ".vhd"; onChange: (v: ".vhdx" | ".vhd") => void }) {
  return (
    <SelectField label="Kind of file" value={value} onChange={(e) => onChange(e.target.value as ".vhdx" | ".vhd")} hint=".vhdx is the current format. .vhd is for hosts that still need it, and holds 2040 GB at most.">
      <option value=".vhdx">.vhdx</option>
      <option value=".vhd">.vhd</option>
    </SelectField>
  );
}

/** A new virtual disk: dynamic (grows as it fills), fixed (all its space now) or differencing (changes on top of a parent). */
export function CreateDiskDialog({ device, folder, onClose }: { device: Device; folder: string; onClose: () => void }) {
  const offline = useOffline(device);
  const [where, setWhere] = useState(folder);
  const [name, setName] = useState("New disk");
  const [ext, setExt] = useState<".vhdx" | ".vhd">(".vhdx");
  const [type, setType] = useState<"dynamic" | "fixed" | "differencing">("dynamic");
  const [size, setSize] = useState("40");
  const [unit, setUnit] = useState<Unit>("GiB");
  const [parent, setParent] = useState("");
  const mib = toMiB(size, unit);
  const problem = nameProblem(name);
  const valid = where !== "" && problem === null && (type === "differencing" ? parent !== "" : mib !== null);
  const path = where ? joinPath(where, name + ext) : "";
  return (
    <RunDialog
      title="New virtual disk"
      label="Create"
      device={device}
      offline={offline}
      operation
      valid={valid}
      onClose={onClose}
      build={(opId) => ({
        action: "hyperv.vhd_create",
        params: { opId, path, type, ...(type === "differencing" ? { parentPath: parent } : { sizeMiB: mib ?? 0 }) },
      })}
    >
      <PathPicker device={device} label="Folder" value={where} mode="folder" empty="Choose a folder on the host" onPick={setWhere} />
      <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} error={problem} autoComplete="off" />
      <FormatField value={ext} onChange={setExt} />
      <SelectField
        label="Type"
        value={type}
        onChange={(e) => setType(e.target.value as typeof type)}
        hint={type === "dynamic" ? "Grows as the machine fills it. The usual choice." : type === "fixed" ? "Takes all its space now. Faster and steadier, and it needs the room." : "Keeps only the changes made on top of a parent disk, which stays as it is."}
      >
        <option value="dynamic">Dynamic</option>
        <option value="fixed">Fixed</option>
        <option value="differencing">Differencing</option>
      </SelectField>
      {type === "differencing" ? (
        <PathPicker device={device} label="Parent disk" value={parent} mode="file" extensions={DISK_FILES} empty="Choose the parent disk" onPick={setParent} />
      ) : (
        <SizeField label="Size" value={size} unit={unit} onValue={setSize} onUnit={setUnit} hint={mib === null ? "Between 3 MiB and 64 TiB." : undefined} />
      )}
    </RunDialog>
  );
}

/** Copy a disk to a new file next to it, or convert it to another type or kind of file. The original always stays. */
export function CopyDialog({ device, target, onClose, convert }: DiskDialogProps & { convert: boolean }) {
  const offline = useOffline(device);
  const d = target.disk;
  const [where, setWhere] = useState(folderOf(d.path));
  const [name, setName] = useState(`${stemOf(d.name)} - ${convert ? "converted" : "copy"}`);
  const [ext, setExt] = useState<".vhdx" | ".vhd">(d.kind === "vhd" ? ".vhd" : ".vhdx");
  const [type, setType] = useState<"dynamic" | "fixed">(d.type === "fixed" ? "dynamic" : "fixed");
  const problem = nameProblem(name);
  const to = joinPath(where, name + ext);
  // The most the new file can take: a copy, the file as it is; a convert to fixed, the whole size; to dynamic, the file as it is. The host refuses when the disk grew.
  const roomMiB = Math.max(1, Math.ceil((convert && type === "fixed" ? d.sizeBytes : d.fileSizeBytes) / UNITS.MiB));
  return (
    <RunDialog
      title={`${convert ? "Convert" : "Copy"} ${d.name}`}
      description={convert ? "Writes a new disk of the type and kind you choose. The original stays as it is." : "Writes a copy of the disk to a new file. The original stays as it is."}
      label={convert ? "Convert" : "Copy"}
      device={device}
      offline={offline}
      operation
      valid={problem === null && where !== ""}
      onClose={onClose}
      build={(opId) => ({ action: convert ? "hyperv.vhd_convert" : "hyperv.vhd_copy", params: { opId, path: d.path, target: to, sizeMiB: roomMiB, ...(convert ? { type } : {}) } })}
    >
      <PathPicker device={device} label="Folder" value={where} mode="folder" empty="Choose a folder on the host" onPick={setWhere} />
      <TextField label="Name of the new disk" value={name} onChange={(e) => setName(e.target.value)} error={problem} autoComplete="off" />
      <FormatField value={ext} onChange={setExt} />
      {convert && (
        <SelectField label="Type" value={type} onChange={(e) => setType(e.target.value as typeof type)} hint="Converting a differencing disk to dynamic or fixed gives one disk that no longer needs its parent.">
          <option value="dynamic">Dynamic</option>
          <option value="fixed">Fixed</option>
        </SelectField>
      )}
    </RunDialog>
  );
}

/** Compact a dynamic or differencing disk that nothing uses. Pretrimmed or Prezeroed says what the guest has already done for it. */
export function CompactDialog({ device, target, onClose }: DiskDialogProps) {
  const offline = useOffline(device);
  const [mode, setMode] = useState<"pretrimmed" | "prezeroed">("pretrimmed");
  const d = target.disk;
  return (
    <RunDialog
      title={`Compact ${d.name}`}
      description="Gives back the space the guest has freed. EasyRMM does not open the disk or look at the guest's files."
      label="Compact"
      device={device}
      offline={offline}
      operation
      onClose={onClose}
      build={(opId) => ({ action: "hyperv.vhd_compact", params: { opId, path: d.path, mode } })}
    >
      <SelectField
        label="Mode"
        value={mode}
        onChange={(e) => setMode(e.target.value as typeof mode)}
        hint="Pretrimmed fits a disk whose guest has already trimmed its free space (a recent Windows does); Prezeroed fits a disk whose free space the guest has filled with zeros."
      >
        <option value="pretrimmed">Pretrimmed</option>
        <option value="prezeroed">Prezeroed</option>
      </SelectField>
      <p className="text-sm text-muted">Now {formatSize(d.sizeBytes)} as the guest sees it, {formatSize(d.fileSizeBytes)} in the file.</p>
    </RunDialog>
  );
}

/** Make a disk larger (live only for a .vhdx on SCSI), or smaller (a detached .vhdx, to its minimum or more). The path is typed to confirm. */
export function ResizeDialog({ device, target, onClose, shrink }: DiskDialogProps & { shrink: boolean }) {
  const offline = useOffline(device);
  const d = target.disk;
  const [size, setSize] = useState(String(Math.round(d.sizeBytes / UNITS.GiB)));
  const [unit, setUnit] = useState<Unit>("GiB");
  const mib = toMiB(size, unit);
  const now = Math.round(d.sizeBytes / UNITS.MiB);
  const min = d.minimumSizeBytes === null ? null : Math.ceil(d.minimumSizeBytes / UNITS.MiB);
  const ok = mib !== null && (shrink ? mib < now && (min === null || mib >= min) : mib > now);
  const hint = shrink
    ? `Now ${formatSize(d.sizeBytes)}${d.minimumSizeBytes !== null ? `; the least it can be is ${formatSize(d.minimumSizeBytes)}` : ""}.`
    : `Now ${formatSize(d.sizeBytes)}. The guest has to extend its partition to use the new space.`;
  return (
    <RunDialog
      title={`${shrink ? "Make smaller" : "Make larger"}: ${d.name}`}
      description={shrink ? "Shrink the partition in the guest first. Data past the new end is lost." : "Disks only grow here; to use the space, extend the partition in the guest."}
      label={shrink ? "Make smaller" : "Make larger"}
      danger={shrink}
      device={device}
      offline={offline}
      operation
      valid={ok}
      onClose={onClose}
      build={(opId) => ({ action: shrink ? "hyperv.vhd_shrink" : "hyperv.vhd_expand", params: { opId, path: d.path, sizeMiB: mib ?? 0 }, subject: d.path })}
    >
      <SizeField label="New size" value={size} unit={unit} onValue={setSize} onUnit={setUnit} hint={hint} />
    </RunDialog>
  );
}

/** Merge a differencing disk into its parent. */
export function MergeDialog({ device, target, onClose }: DiskDialogProps) {
  const offline = useOffline(device);
  const d = target.disk;
  return (
    <RunDialog
      title={`Merge ${d.name} into its parent`}
      description={`Writes the changes in this disk into its parent${d.parentPath ? `, ${d.parentPath}` : ""}. Nothing else may use either disk; EasyRMM refuses when anything does.`}
      label="Merge"
      danger
      device={device}
      offline={offline}
      operation
      onClose={onClose}
      build={(opId) => ({ action: "hyperv.vhd_merge", params: { opId, path: d.path }, subject: d.path })}
    />
  );
}

/** Delete a disk or ISO file that no virtual machine, checkpoint, DVD drive or other disk uses. */
export function DeleteDiskDialog({ device, target, onClose }: DiskDialogProps) {
  const offline = useOffline(device);
  const d = target.disk;
  return (
    <RunDialog
      title={`Delete ${d.name}`}
      description="Deletes the file from the host. EasyRMM checks again that nothing uses it, and refuses when anything does."
      label="Delete"
      danger
      device={device}
      offline={offline}
      onClose={onClose}
      build={() => ({ action: "hyperv.vhd_delete", params: { path: d.path }, subject: d.path })}
    />
  );
}

/** Take a disk out of a virtual machine. The file is kept. */
export function DetachDialog({ device, target, onClose }: DiskDialogProps) {
  const offline = useOffline(device);
  const drive = target.drive;
  if (!drive) return null;
  return (
    <RunDialog
      title={`Detach ${target.disk.name}`}
      description={`Takes the disk out of ${drive.vm.name}. The file stays on the host.${drive.controller === "ide" ? " Turn the machine off first: Hyper-V removes an IDE drive only then." : ""}`}
      label="Detach"
      device={device}
      offline={offline}
      onClose={onClose}
      build={() => ({
        action: "hyperv.vm_disk_detach",
        params: { vmId: drive.vm.id, vmName: drive.vm.name, controller: drive.controller, number: drive.number, location: drive.location },
        subject: drive.vm.name,
      })}
    />
  );
}
