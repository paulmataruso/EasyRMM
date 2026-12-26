/** What Hyper-V says about a configuration it is asked to register, in words a person can act on (WP-T). */

/** One problem of `hyperv.import_check`: Hyper-V's own message number and text, and where it is. */
export interface CheckedProblem {
  code: number;
  message: string;
  /** "adapter", "disk" or "other". */
  kind: string;
}

/** One disk or removable image the configuration names. */
export interface CheckedDisk {
  kind: string;
  name: string;
  path: string;
  state: string;
}

export interface CheckedAdapter {
  name: string;
  switchId: string;
  switchMissing: boolean;
}

/** What `hyperv.import_check` answers. The planned virtual machine it made is gone when this arrives. */
export interface ImportCheck {
  opId: string;
  name: string;
  id: string;
  generation: number;
  version: string;
  root: string;
  vmcx: string;
  idInUse: boolean;
  disks: CheckedDisk[];
  adapters: CheckedAdapter[];
  problems: CheckedProblem[];
}

/** The message numbers Hyper-V uses that are seen on an import, each with what it means here and what to do. Others are shown with their number. */
const KNOWN: Record<number, string> = {
  33012: "A network adapter was connected to a virtual switch this computer does not have. Choose a switch for it below, or leave it disconnected.",
  40010: "A virtual disk file the configuration names is not where it says. The copy in the folder is used when there is one.",
  18072: "A virtual machine with this ID is already registered on this computer. Give the imported one a new ID.",
  19610: "Hyper-V could not register the virtual machine because its configuration has errors it could not resolve.",
};

/** The sentence for one problem. An unknown message number is shown as "Hyper-V reports a problem", with the number and Hyper-V's own text. */
export function incompatibilityText(p: Pick<CheckedProblem, "code" | "message">): string {
  const known = KNOWN[p.code];
  if (known) return known;
  const text = p.message.trim();
  return `Hyper-V reports a problem (code ${p.code})${text ? `: ${text}` : "."}`;
}

/** Problems that choosing a switch or ejecting an image solves are not blockers; the others stop the import. */
export function blockingProblems(problems: CheckedProblem[]): CheckedProblem[] {
  return problems.filter((p) => p.kind !== "adapter");
}

/** Disk states that refuse the import: the file is missing from the folder, outside it, another machine's, not a disk file, or a physical disk. */
export const REFUSING_DISK_STATES: ReadonlySet<string> = new Set(["missing", "outside", "in_use", "not_a_disk", "passthrough"]);

const DISK_STATE: Record<string, string> = {
  ok: "In the folder.",
  repointed: "The copy in the folder is used, not the one the configuration names.",
  ejected: "Not in the folder, so it is detached (an image outside the folder is never attached).",
  missing: "The file is not in the folder.",
  outside: "There is no copy in the folder, and a disk from somewhere else on this computer is never attached.",
  in_use: "Another virtual machine uses this file.",
  not_a_disk: "This is not a virtual disk file.",
  passthrough: "A physical disk cannot be imported.",
};

export function diskStateText(state: string): string {
  return DISK_STATE[state] ?? `Hyper-V reports a problem with this disk (${state}).`;
}

/** The disks that stop the import, in the order the configuration lists them. */
export function refusingDisks(disks: CheckedDisk[]): CheckedDisk[] {
  return disks.filter((d) => REFUSING_DISK_STATES.has(d.state));
}

/** Whether the check found something that stops the import. */
export function importBlocked(c: ImportCheck): boolean {
  return refusingDisks(c.disks).length > 0 || blockingProblems(c.problems).length > 0;
}

/** What hyperv.import_share_check answers: the list of files of an export on a share, and whether the files are there. */
export interface ShareChecked {
  name: string;
  id: string;
  generation: number;
  idInUse: boolean;
  files: number;
  totalBytes: number;
  encryption: "encrypted" | "plain" | "unknown";
  missing: string[];
}
