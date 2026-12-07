import type { OfficeFamily, OfficeOptions, OfficeProduct, OfficeRemoveOld, OfficeRequest } from "../../api/types";

/** Office installs are large; the default is the longest a job may run (4 hours). */
export const OFFICE_TIMEOUT = 4 * 3600;

/** More computers than this at once is a lot of traffic from Microsoft; the review page suggests groups. */
export const OFFICE_GROUP_ADVICE = 10;

const ALL_STEPS = [
  { id: "edition", label: "Edition", title: "Which Office?" },
  { id: "setup", label: "Languages", title: "Languages, architecture and apps" },
  { id: "activation", label: "Activation", title: "Activation" },
  { id: "remove", label: "Older Office", title: "Older Office" },
  { id: "save", label: "Save", title: "Save these choices" },
  { id: "review", label: "Review", title: "Review and install" },
] as const;

export type OfficeStepId = (typeof ALL_STEPS)[number]["id"];

/**
 * The steps of the wizard. Installing has them all, with saving the choices as an optional step before
 * the review. Editing a catalog package has no computers to install on and nothing to remove, so it
 * stops at saving (a saved package never closes apps or removes older Office).
 */
export function officeSteps(catalog: boolean): readonly { id: OfficeStepId; label: string; title: string }[] {
  return catalog ? ALL_STEPS.filter((s) => s.id !== "remove" && s.id !== "review") : ALL_STEPS;
}

export const OFFICE_STEPS = officeSteps(false);

/** What a saved package keeps: the choices that do not lose data. Closing apps and removing older Office are never saved. */
export function buildSavedRequest(c: OfficeChoices, options: OfficeOptions): OfficeRequest {
  const r = buildRequest(c, options, true);
  delete r.closeApps;
  return { ...r, removeOld: "none" };
}

/** The name a saved package gets until the operator types another. */
export function defaultPackageName(c: OfficeChoices, options: OfficeOptions): string {
  const suite = options.products.find((x) => x.id === c.suite)?.name ?? "Office";
  return `${suite} (${c.edition === "32" ? "32" : "64"}-bit)`;
}

/** What is wrong with a package name (the server's rule for a catalog identifier), in a sentence; empty when fine. */
export function packageNameProblem(name: string): string {
  const n = name.trim();
  if (n === "") return "Give the package a name.";
  if (!/^[A-Za-z0-9][A-Za-z0-9._+:() -]{0,127}$/.test(n)) return "Use up to 128 letters, digits and . _ - + : ( ) and spaces, starting with a letter or digit.";
  return "";
}

/** The wizard's choices from a saved Office request, to edit a package. */
export function choicesFromRequest(req: OfficeRequest, options: OfficeOptions): OfficeChoices {
  const byId = (id: string) => options.products.find((p) => p.id === id);
  const first = (role: OfficeProduct["role"]) => req.products.find((id) => byId(id)?.role === role) ?? "";
  const suite = first("suite");
  const family = byId(suite || req.products[0] || "")?.family ?? "m365";
  const base = defaultChoices(options, family);
  return {
    ...base,
    suite: suite || base.suite,
    visio: first("visio"),
    project: first("project"),
    eea: req.eea ?? false,
    channel: req.channel || base.channel,
    version: req.version ?? "",
    edition: req.edition === "32" ? "32" : "64",
    languages: req.languages && req.languages.length > 0 ? req.languages : base.languages,
    excludeApps: req.excludeApps ?? [],
    kmsCustom: !!req.activation.kmsHost,
    kmsHost: req.activation.kmsHost ?? "",
    kmsPort: req.activation.kmsPort ? String(req.activation.kmsPort) : "",
    shared: req.shared ?? false,
    removeOld: "none",
    closeApps: false,
  };
}

/** Everything the wizard collects. The request sent to the server is built from it. */
export interface OfficeChoices {
  family: OfficeFamily;
  /** The main suite's product ID. */
  suite: string;
  /** Visio and Project product IDs; empty for none. */
  visio: string;
  project: string;
  eea: boolean;
  channel: string;
  /** Empty is the newest build. */
  version: string;
  edition: "32" | "64";
  /** In the order chosen; the first is the display language. */
  languages: string[];
  excludeApps: string[];
  /** KMS: false finds the host through DNS. */
  kmsCustom: boolean;
  kmsHost: string;
  kmsPort: string;
  shared: boolean;
  removeOld: OfficeRemoveOld;
  closeApps: boolean;
}

export function productsOf(options: OfficeOptions, family: OfficeFamily, role: OfficeProduct["role"]): OfficeProduct[] {
  return options.products.filter((p) => p.family === family && p.role === role);
}

/** The starting choices for a family: its first suite, its own channel, English if offered. */
export function defaultChoices(options: OfficeOptions, family: OfficeFamily = "m365", keep?: Partial<OfficeChoices>): OfficeChoices {
  const info = options.families.find((f) => f.id === family);
  const english = options.languages.find((l) => l.id === "en-us");
  return {
    family,
    suite: productsOf(options, family, "suite")[0]?.id ?? "",
    visio: "",
    project: "",
    eea: false,
    channel: info?.defaultChannel ?? "",
    version: "",
    edition: keep?.edition ?? "64",
    languages: keep?.languages ?? (english ? [english.id] : []),
    excludeApps: [],
    kmsCustom: keep?.kmsCustom ?? false,
    kmsHost: keep?.kmsHost ?? "",
    kmsPort: keep?.kmsPort ?? "",
    shared: false,
    removeOld: keep?.removeOld ?? "none",
    closeApps: keep?.closeApps ?? false,
  };
}

const HOST = /^[A-Za-z0-9][A-Za-z0-9.-]*$/;

/** What is wrong with a KMS host, in a sentence; empty when it is fine or empty (DNS finds it). */
export function kmsHostProblem(host: string): string {
  const h = host.trim();
  if (h === "") return "";
  if (/^[a-z][a-z0-9+.-]*:\/\//i.test(h) || h.includes("/")) return "Type the host name only, without http:// or a path.";
  if (h.includes(":")) return "Type the port in the Port box, and use a host name or IPv4 address (no IPv6).";
  if (h.length > 253) return "A host name is at most 253 characters.";
  if (!HOST.test(h)) return "Use letters, digits, dots and hyphens, starting with a letter or digit.";
  return "";
}

/** What is wrong with a KMS port, in a sentence; empty when it is fine or empty (1688). */
export function kmsPortProblem(port: string): string {
  const p = port.trim();
  if (p === "") return "";
  if (!/^[0-9]{1,5}$/.test(p) || Number(p) < 1 || Number(p) > 65535) return "Use a port from 1 to 65535.";
  return "";
}

/** The product IDs of a choice, suite first (the server names the job after the first). */
export function productIds(c: OfficeChoices): string[] {
  return [c.suite, c.visio, c.project].filter((id) => id !== "");
}

/** The `office` object of the job. acceptEula is set by the caller (the review page's checkbox). */
export function buildRequest(c: OfficeChoices, options: OfficeOptions, acceptEula: boolean): OfficeRequest {
  const volume = options.families.find((f) => f.id === c.family)?.licensing === "volume";
  const host = c.kmsCustom ? c.kmsHost.trim() : "";
  const port = c.kmsPort.trim();
  return {
    products: productIds(c),
    channel: c.channel,
    ...(c.version ? { version: c.version } : {}),
    edition: c.edition,
    languages: c.languages,
    ...(c.excludeApps.length > 0 ? { excludeApps: c.excludeApps } : {}),
    ...(c.family === "m365" && c.eea ? { eea: true } : {}),
    removeOld: c.removeOld,
    ...(c.closeApps ? { closeApps: true } : {}),
    ...(c.family === "m365" && c.shared ? { shared: true } : {}),
    activation: volume
      ? { mode: "kms", ...(host ? { kmsHost: host } : {}), ...(host && port ? { kmsPort: Number(port) } : {}) }
      : { mode: "signin" },
    acceptEula,
  };
}

/** "November 2026" from "2026-11-19"; empty when it is not a date. */
export function monthOf(date?: string): string {
  if (!date) return "";
  const d = new Date(`${date}T00:00:00Z`);
  return Number.isNaN(d.getTime()) ? "" : d.toLocaleDateString("en", { month: "long", year: "numeric", timeZone: "UTC" });
}

export function buildLabel(b: { version: string; availableOn?: string }): string {
  const m = monthOf(b.availableOn);
  return m ? `${b.version}, ${m}` : b.version;
}

/** "Office LTSC Professional Plus 2024 and Visio LTSC Professional 2024". */
export function productNames(c: OfficeChoices, options: OfficeOptions): string {
  return productIds(c)
    .map((id) => options.products.find((x) => x.id === id)?.name ?? id)
    .join(" and ");
}
