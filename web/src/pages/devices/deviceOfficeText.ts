import type { OfficeAction, OfficeChannel, OfficeOptions, OfficeProduct, OfficeSoftwareInput, Package } from "../../api/types";

/**
 * The Office row on a device's Software tab (ADR-0105). The programs are the Click-to-Run entries of the
 * installed-programs list, the same list win.software.office-version reads its product names from: Microsoft 365
 * Apps, Office LTSC and the Visio and Project that go with them. Office installed from Windows Installer
 * packages (2016 and older) is not Click-to-Run and is left to Windows Update.
 */
const OFFICE_PROGRAM = /^microsoft (365 apps|office|visio|project)\b/i;

export function officePrograms(packages: Package[]): Package[] {
  return packages.filter((p) => OFFICE_PROGRAM.test(p.name) && !/language pack|proofing tools|mui/i.test(p.name));
}

/** The suite first, then Visio and Project: what the row names. */
export function officeSummary(programs: Package[]): { title: string; version: string; bits: string } {
  const suite = programs.find((p) => /^microsoft (365 apps|office)\b/i.test(p.name)) ?? programs[0];
  if (!suite) return { title: "Microsoft Office", version: "", bits: "" };
  const name = (p: Package) => p.name.replace(/\s+-\s+[a-z]{2,3}(-[a-z0-9]+)*$/i, "");
  const extra = programs.filter((p) => p !== suite).map(name);
  const arch = suite.arch.toLowerCase();
  const bits = arch === "x64" || arch === "amd64" ? "64-bit" : arch === "x86" ? "32-bit" : arch === "arm64" ? "ARM64" : "";
  return { title: [name(suite), ...extra].join(", "), version: suite.version, bits };
}

/** The product IDs of the installed programs, matched by name against the server's product list. */
export function installedProductIds(programs: Package[], options: OfficeOptions): string[] {
  const norm = (s: string) => s.toLowerCase().replace(/^microsoft\s+/, "").replace(/\s+-\s+[a-z]{2,3}(-[a-z0-9]+)*$/, "").trim();
  const ids: string[] = [];
  for (const prog of programs) {
    const n = norm(prog.name);
    const hit = options.products
      .filter((p) => !p.id.includes("EEA"))
      .filter((p) => norm(p.name) === n || n.includes(norm(p.name)))
      .sort((a, b) => b.name.length - a.name.length)[0];
    if (hit && !ids.includes(hit.id)) ids.push(hit.id);
  }
  return ids;
}

/** The channels the installed products may move to: those their family can use. */
export function channelsFor(ids: string[], options: OfficeOptions): OfficeChannel[] {
  const products = ids.map((id) => options.products.find((p) => p.id === id)).filter((p): p is OfficeProduct => !!p);
  const suite = products.find((p) => p.role === "suite") ?? products[0];
  if (!suite) return [];
  return options.channels.filter((c) => c.families.includes(suite.family));
}

export const OFFICE_ACTION_LABELS: Record<Exclude<OfficeAction, "install">, string> = {
  update: "Update",
  repair: "Repair",
  change_channel: "Change channel",
  uninstall: "Uninstall",
};

export interface OfficeActionChoices {
  action: Exclude<OfficeAction, "install">;
  deviceId: string;
  productIds: string[];
  channel: string;
  closeApps: boolean;
  acceptEula: boolean;
  /** Volume products activate with KMS; the script does not touch activation on these actions. */
  volume: boolean;
}

/** What each action needs the server to be told. Update, repair and uninstall act on what is installed. */
export function buildOfficeActionInput(c: OfficeActionChoices): OfficeSoftwareInput {
  const change = c.action === "change_channel";
  return {
    deviceIds: [c.deviceId],
    manager: "office",
    action: c.action,
    package: change && c.productIds[0] ? c.productIds[0] : "Office",
    office: {
      products: change ? c.productIds : [],
      ...(change ? { channel: c.channel } : {}),
      closeApps: c.closeApps,
      activation: { mode: change && c.volume ? "kms" : "signin" },
      acceptEula: c.action === "update" || change ? c.acceptEula : undefined,
    },
    timeoutSeconds: 0,
    waitHours: 0,
  };
}

/** Plain words for what the action does, shown above its choices. */
export const OFFICE_ACTION_TEXT: Record<Exclude<OfficeAction, "install">, string> = {
  update: "Asks Office to download and install the newest build of its update channel now. Open Office apps stay open and finish updating when they are closed.",
  repair: "Runs Office's quick repair. It keeps settings and documents, and takes a few minutes.",
  change_channel: "Moves the installed Office to another update channel. The switch completes at the next update, so Office is asked to update straight away.",
  uninstall: "Removes the Click-to-Run Office from this computer: every Office app, Visio and Project installed with it. Documents are kept. This cannot be undone from here; install Office again to get it back.",
};
