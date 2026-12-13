import type { ComponentType } from "react";
import type { Device, Permission } from "../../../../../api/types";

// The results of the virtual disk reads (ADR-0099 section 10, WP-ST) and what a disk action works on.

export interface DiskUser {
  /** vm, checkpoint, dvd, parent (an ancestor of an attached disk) or child (the parent of an unattached differencing disk). */
  kind: string;
  id: string;
  name: string;
}

export interface Disk {
  id: string;
  name: string;
  path: string;
  /** vhd, vhdx, avhdx or iso. */
  kind: string;
  modified: string | null;
  fileSizeBytes: number;
  format: string;
  /** dynamic, fixed or differencing; empty for an ISO or a file Hyper-V cannot read. */
  type: string;
  sizeBytes: number;
  minimumSizeBytes: number | null;
  parentPath: string;
  attached: boolean;
  readable: boolean;
  users: DiskUser[];
  unused: boolean;
}

export interface DiskList {
  path: string;
  parent: string;
  items: Disk[];
  truncated: boolean;
  scanTruncated: boolean;
}

/** The start result of a disk operation (contract section 7.1). */
export interface Started {
  opId: string;
  jobId: string | null;
  state: string;
  alreadyStarted: boolean;
}

/** The VM and the drive a disk is seen from in a VM's card. */
export interface DriveRef {
  vm: { id: string; name: string; state: string; generation: number };
  controller: string;
  number: number;
  location: number;
}

/** What an action works on: the file, and in a VM's card the drive it is attached as. */
export interface DiskTarget {
  disk: Disk;
  drive?: DriveRef;
}

export interface DiskDialogProps {
  device: Device;
  target: DiskTarget;
  onClose: () => void;
}

export interface DiskAction {
  key: string;
  label: string;
  permission: Permission;
  /** The risk tier (ADR-0076): 2 and 3 are disabled while the computer is offline. */
  tier: 1 | 2 | 3;
  tone?: "danger";
  order: number;
  /** Shown only for targets this says yes to. */
  when: (t: DiskTarget) => boolean;
  /** Shown but disabled, with the reason, when the disk cannot take it now. */
  unavailable?: (t: DiskTarget) => string | null;
  dialog: ComponentType<DiskDialogProps>;
}

/** Who has a disk, as one sentence ("Used by the virtual machine hv-guest-1"), or null when nobody does. */
export function usedBy(users: DiskUser[]): string | null {
  if (users.length === 0) return null;
  const vms = users.filter((u) => u.kind === "vm").map((u) => u.name);
  if (vms.length > 0) return `Used by the virtual machine ${vms.join(", ")}`;
  const cps = users.filter((u) => u.kind === "checkpoint");
  if (cps.length > 0) return "Used by a checkpoint";
  if (users.some((u) => u.kind === "dvd")) return "Inserted in a DVD drive";
  return "Another disk depends on it as its parent";
}

/** A disk file's folder, and the same folder with a name added (the host's paths are Windows paths). */
export function folderOf(path: string): string {
  const i = path.lastIndexOf("\\");
  return i <= 2 ? path.slice(0, 3) : path.slice(0, i);
}
export function joinPath(folder: string, name: string): string {
  return folder.endsWith("\\") ? folder + name : `${folder}\\${name}`;
}
export function stemOf(name: string): string {
  const i = name.lastIndexOf(".");
  return i > 0 ? name.slice(0, i) : name;
}

const MIB = 1024 * 1024;
export const UNITS = { MiB: MIB, GiB: 1024 * MIB, TiB: 1024 * 1024 * MIB } as const;
export type Unit = keyof typeof UNITS;
/** A size the person typed as whole mebibytes (what the actions take), or null when it is not a size. */
export function toMiB(value: string, unit: Unit): number | null {
  const n = Number(value.replace(",", "."));
  if (!Number.isFinite(n) || n <= 0) return null;
  const mib = Math.round((n * UNITS[unit]) / MIB);
  return mib >= 3 && mib <= 64 * 1024 * 1024 ? mib : null;
}

/** A file name Windows accepts for a new disk. */
export function nameProblem(name: string): string | null {
  if (name.trim() === "") return "Give the file a name.";
  if (name !== name.trim()) return "The name must not start or end with a space.";
  if (/[\\/:*?"<>|[\]`]/.test(name)) return 'The name must not contain \\ / : * ? " < > | [ ] or `.';
  return null;
}
