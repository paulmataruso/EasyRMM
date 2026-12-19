/** WP-I: what `hyperv.iso_list` answers, and the rules the console checks before it asks the server (the server and the computer check them again). */

export interface IsoMount {
  vmId: string;
  vmName: string;
  kind: "drive" | "checkpoint";
}

export interface IsoRow {
  name: string;
  path: string;
  sizeBytes: number;
  modifiedAt: string | null;
  /** Set only for an image EasyRMM downloaded and checked, while the file is the one it checked. */
  sha256: string | null;
  fetchedAt: string | null;
  verified: boolean;
  mountedOn: IsoMount[];
}

/** A download that is open for a file of the folder. */
export interface IsoPart {
  opId: string;
  path: string;
  state: string;
  step: string;
  percent: number;
}

export interface IsoList {
  folder: string;
  items: IsoRow[];
  fetching: IsoPart[];
  truncated: boolean;
}

/** The size an image download may be (16 GiB), as the server and the computer enforce it. */
export const MAX_ISO_BYTES = 16 * 2 ** 30;

const SHA256 = /^[0-9a-fA-F]{64}$/;
const INTERNAL_SUFFIXES = [".localhost", ".local", ".localdomain", ".internal", ".intranet", ".lan", ".home", ".corp", ".private", ".home.arpa", ".test", ".invalid", ".example"];

export function isSha256(text: string): boolean {
  return SHA256.test(text.trim());
}

/**
 * Why an address cannot be downloaded from, or "": https only, no user name or password, no port other than 443, a host named in DNS (not a number), and no name
 * that is only valid inside a network. The computer also resolves the name and refuses a private result; only it can.
 */
export function urlProblem(text: string): string {
  const s = text.trim();
  if (s === "") return "";
  let u: URL;
  try {
    u = new URL(s);
  } catch {
    return "This is not an address.";
  }
  if (u.protocol !== "https:") return "Only https addresses are allowed.";
  if (u.username !== "" || u.password !== "") return "The address must not carry a user name or a password.";
  if (u.port !== "" && u.port !== "443") return "Only the standard https port (443) is allowed.";
  const host = u.hostname.toLowerCase().replace(/\.$/, "");
  if (host.startsWith("[") || /^[0-9.]+$/.test(host) || /^0x[0-9a-f.]*$/.test(host)) return "Give the address with a name, not a number.";
  if (!host.includes(".") || host === "localhost" || INTERNAL_SUFFIXES.some((x) => host.endsWith(x))) return "The address must name a host on the internet.";
  return "";
}

/** Why a file name cannot be the name of an image, or "". */
export function nameProblem(name: string): string {
  const n = name.trim();
  if (n === "") return "";
  if (!/^[A-Za-z0-9][A-Za-z0-9 ._()+-]{0,95}\.iso$/i.test(n)) return "Use a plain file name ending in .iso.";
  if (/\.part\.iso$/i.test(n)) return "A name ending in .part.iso is the name of a download that is not finished.";
  if (n.includes("..")) return "The name must not contain ..";
  return "";
}

/** The file name an address suggests: the last part of its path when it ends in .iso, else "". */
export function nameFromUrl(text: string): string {
  try {
    const last = decodeURIComponent(new URL(text.trim()).pathname.split("/").pop() ?? "");
    return /\.iso$/i.test(last) && nameProblem(last) === "" ? last : "";
  } catch {
    return "";
  }
}

export function joinPath(folder: string, name: string): string {
  const f = folder.trim().replace(/[\\/]+$/, "");
  return f === "" || name.trim() === "" ? "" : `${f}\\${name.trim()}`;
}

/** The machines that hold an image in a drive (a checkpoint's drive is not a machine's: it is told apart). */
export function drivesOf(row: IsoRow): IsoMount[] {
  return row.mountedOn.filter((m) => m.kind === "drive");
}

export function mountedText(row: IsoRow): string {
  if (row.mountedOn.length === 0) return "";
  const names = [...new Set(row.mountedOn.map((m) => (m.kind === "checkpoint" ? `${m.vmName} (a checkpoint)` : m.vmName)))];
  return names.join(", ");
}

const STEPS: Record<string, string> = {
  download: "Downloading",
  complete: "Finishing the download",
  hash: "Checking the SHA-256",
  promote: "Giving the image its name",
};

export function stepText(step: string): string {
  return STEPS[step] ?? "Working";
}

/** The first characters of a hash, for a table. */
export function shortHash(sha: string | null): string {
  return sha ? `${sha.slice(0, 12)}…` : "";
}
