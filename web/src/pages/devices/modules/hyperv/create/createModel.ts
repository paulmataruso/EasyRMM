// The New VM wizard's state, its checks and the request it sends (ADR-0099 section 4, WP-C). The checks are the server's own, so a field is
// refused on the page before it is refused by the server, and a person sees the same sentence either way.

export type DiskMode = "none" | "new" | "existing" | "differencing" | "copy";
export type DiskType = "dynamic" | "fixed";

export interface CreateState {
  name: string;
  generation: 1 | 2;
  /** The folder the machine's own folder is made in. Empty while the host's default is not known: the host uses its own then. */
  folder: string;
  cpuCount: number;
  memoryMB: number;
  dynamic: boolean;
  minMB: number;
  maxMB: number;
  diskMode: DiskMode;
  diskType: DiskType;
  diskSizeGB: number;
  /** The disk to attach (existing), or where a new, differencing or copied disk goes (empty: the machine's own folder). */
  diskPath: string;
  parentPath: string;
  sourcePath: string;
  switchId: string;
  vlanId: number;
  isoPath: string;
  secureBoot: boolean;
  template: string;
  tpm: boolean;
  start: boolean;
}

export const SECURE_BOOT_TEMPLATES: { value: string; label: string }[] = [
  { value: "MicrosoftWindows", label: "Microsoft Windows" },
  { value: "MicrosoftUEFICertificateAuthority", label: "Microsoft UEFI Certificate Authority (Linux)" },
  { value: "OpenSourceShieldedVM", label: "Open Source Shielded VM" },
];

export const DISK_MODES: { value: DiskMode; label: string }[] = [
  { value: "new", label: "A new blank disk" },
  { value: "existing", label: "An existing disk" },
  { value: "differencing", label: "A differencing disk on a parent" },
  { value: "copy", label: "A copy of a disk (a template)" },
  { value: "none", label: "No disk yet" },
];

/** Defaults that make a working machine: generation 2, 2 CPUs, 2 GB of memory, a new 80 GB dynamic disk, Secure Boot for Windows. */
export function initialState(folder = ""): CreateState {
  return {
    name: "", generation: 2, folder, cpuCount: 2, memoryMB: 2048, dynamic: false, minMB: 512, maxMB: 8192,
    diskMode: "new", diskType: "dynamic", diskSizeGB: 80, diskPath: "", parentPath: "", sourcePath: "",
    switchId: "", vlanId: 0, isoPath: "", secureBoot: true, template: "MicrosoftWindows", tpm: false, start: false,
  };
}

const NAME_FORBIDDEN = /[*?[\]`\\/:"<>|]/;

/** Why a name cannot be used, or "" (the same rule as the server's: nothing a cmdlet could read as a pattern or a path). */
export function nameProblem(name: string): string {
  if (name.trim() === "") return "Give the machine a name.";
  if (name !== name.trim()) return "The name must not start or end with a space.";
  if (name.length > 100) return "The name is at most 100 characters.";
  if (NAME_FORBIDDEN.test(name)) return "The name must not contain * ? [ ] ` \\ / : \" < > |.";
  if (/[\u0000-\u001f\u007f]/.test(name)) return "The name must not contain control characters.";
  return "";
}

const extOf = (p: string): string => {
  const i = p.lastIndexOf(".");
  return i < 0 || p.lastIndexOf("\\") > i ? "" : p.slice(i).toLowerCase();
};
const isDisk = (p: string) => extOf(p) === ".vhdx" || extOf(p) === ".vhd";

/** A path the way the server takes it: an absolute path on a local drive, no pattern characters. */
export function pathProblem(p: string): string {
  if (!/^[A-Za-z]:\\/.test(p)) return "Use an absolute path on a local drive, such as D:\\VMs.";
  if (/[*?[\]`/<>"|]/.test(p) || p.slice(2).includes(":")) return "The path must not contain * ? [ ] ` / : < > \" |.";
  if (p.slice(3).split("\\").some((s) => s === "." || s === "..")) return "The path must not contain . or .. parts.";
  return "";
}

export type Problems = Partial<Record<keyof CreateState, string>>;

/** Every field that cannot be sent as it is, with the sentence that says why. An empty object means the request is valid. */
export function problems(s: CreateState): Problems {
  const p: Problems = {};
  const n = nameProblem(s.name);
  if (n) p.name = n;
  if (s.folder !== "" && pathProblem(s.folder)) p.folder = pathProblem(s.folder);
  if (!Number.isInteger(s.cpuCount) || s.cpuCount < 1 || s.cpuCount > 240) p.cpuCount = "Use 1 to 240 processors.";
  const even = (v: number) => Number.isInteger(v) && v % 2 === 0;
  if (!Number.isInteger(s.memoryMB) || s.memoryMB < 32) p.memoryMB = "Use at least 32 MB.";
  else if (!even(s.memoryMB)) p.memoryMB = "Memory is a multiple of 2 MB.";
  else if (s.memoryMB > 12 * 1024 * 1024) p.memoryMB = "Hyper-V takes at most 12 TB.";
  if (s.dynamic) {
    if (!Number.isInteger(s.minMB) || s.minMB < 32 || !even(s.minMB)) p.minMB = "Use at least 32 MB, in multiples of 2 MB.";
    else if (!p.memoryMB && s.minMB > s.memoryMB) p.minMB = "The minimum must not be above the startup memory.";
    if (!Number.isInteger(s.maxMB) || !even(s.maxMB) || s.maxMB > 12 * 1024 * 1024) p.maxMB = "Use a multiple of 2 MB, at most 12 TB.";
    else if (!p.memoryMB && s.maxMB < s.memoryMB) p.maxMB = "The maximum must not be below the startup memory.";
  }
  if (s.diskMode === "new") {
    if (!Number.isInteger(s.diskSizeGB) || s.diskSizeGB < 1 || s.diskSizeGB > 65536) p.diskSizeGB = "Use 1 to 65,536 GB.";
  }
  const file = (key: "diskPath" | "parentPath" | "sourcePath", required: boolean, what: string) => {
    const v = s[key];
    if (v === "") {
      if (required) p[key] = `Choose ${what}.`;
      return;
    }
    if (pathProblem(v)) p[key] = pathProblem(v);
    else if (!isDisk(v)) p[key] = "This must be a .vhdx or .vhd file.";
    else if (s.generation === 2 && extOf(v) === ".vhd") p[key] = "A generation 2 machine needs a .vhdx disk.";
  };
  if (s.diskMode !== "none") file("diskPath", s.diskMode === "existing", "the disk");
  if (s.diskMode === "differencing") file("parentPath", true, "the parent disk");
  if (s.diskMode === "copy") file("sourcePath", true, "the disk to copy");
  if (!Number.isInteger(s.vlanId) || s.vlanId < 0 || s.vlanId > 4094) p.vlanId = "Use 0 (none) to 4094.";
  if (s.isoPath !== "") {
    if (pathProblem(s.isoPath)) p.isoPath = pathProblem(s.isoPath);
    else if (extOf(s.isoPath) !== ".iso") p.isoPath = "This must be an .iso file.";
  }
  return p;
}

/** A fixed or a copied disk is written in full: the machine appears when the host has finished, which takes a while. */
export function writesDisk(s: CreateState): boolean {
  return s.diskMode === "copy" || (s.diskMode === "new" && s.diskType === "fixed");
}

/** The request vm_create takes: only what applies to the choices made, so a generation 1 machine sends no Secure Boot or TPM. */
export function buildRequest(s: CreateState, opId: string): Record<string, unknown> {
  const r: Record<string, unknown> = {
    opId,
    name: s.name,
    generation: s.generation,
    cpuCount: s.cpuCount,
    memoryStartupMB: s.memoryMB,
    diskMode: s.diskMode,
    start: s.start,
  };
  if (s.folder !== "") r.path = s.folder;
  if (s.dynamic) Object.assign(r, { memoryDynamic: true, memoryMinMB: s.minMB, memoryMaxMB: s.maxMB });
  if (s.diskMode === "new") Object.assign(r, { diskType: s.diskType, diskSizeGB: s.diskSizeGB });
  if (s.diskMode === "differencing") r.parentPath = s.parentPath;
  if (s.diskMode === "copy") r.sourcePath = s.sourcePath;
  if (s.diskMode !== "none" && s.diskPath !== "") r.diskPath = s.diskPath;
  if (s.switchId !== "") {
    r.switchId = s.switchId;
    if (s.vlanId > 0) r.vlanId = s.vlanId;
  }
  if (s.isoPath !== "") r.isoPath = s.isoPath;
  if (s.generation === 2) {
    r.secureBoot = s.secureBoot;
    if (s.secureBoot) r.secureBootTemplate = s.template;
    if (s.tpm) r.tpm = true;
  }
  return r;
}
