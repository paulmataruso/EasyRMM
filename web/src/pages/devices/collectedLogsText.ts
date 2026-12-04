import type { CollectedLogBucket, CollectedLogEvent } from "../../api/types";

/** The ranges the Collected logs tab offers. */
export const COLLECTED_SPANS = [
  { value: "1h", label: "Last hour", hours: 1 },
  { value: "6h", label: "Last 6 hours", hours: 6 },
  { value: "24h", label: "Last 24 hours", hours: 24 },
  { value: "7d", label: "Last 7 days", hours: 24 * 7 },
  { value: "30d", label: "Last 30 days", hours: 24 * 30 },
] as const;

export const DEFAULT_COLLECTED_SPAN = "24h";

/** A bar of the timeline: a stretch of whole hours. */
export interface TimelineBar {
  /** Start of the stretch, ISO. */
  start: string;
  /** End of the stretch, ISO (exclusive). */
  end: string;
  events: number;
  /** Events at warn and error, which the bar shows apart. */
  attention: number;
}

const HOUR = 3_600_000;

/** At most this many bars, so that thirty days stay readable. */
export const MAX_BARS = 48;

/**
 * Groups hourly facts into bars covering since..until: one bar per hour while that fits, otherwise stretches of equal
 * whole hours. Empty stretches are kept, so that a quiet period reads as quiet and not as missing.
 */
export function timelineBars(buckets: CollectedLogBucket[], since: string, until: string, source = ""): TimelineBar[] {
  const from = Math.floor(Date.parse(since) / HOUR) * HOUR;
  const to = Math.ceil(Date.parse(until) / HOUR) * HOUR;
  if (!Number.isFinite(from) || !Number.isFinite(to) || to <= from) return [];
  const hours = Math.round((to - from) / HOUR);
  const per = Math.max(1, Math.ceil(hours / MAX_BARS));
  const count = Math.ceil(hours / per);
  const bars: TimelineBar[] = Array.from({ length: count }, (_, i) => ({
    start: new Date(from + i * per * HOUR).toISOString(),
    end: new Date(Math.min(from + (i + 1) * per * HOUR, to)).toISOString(),
    events: 0,
    attention: 0,
  }));
  for (const b of buckets) {
    if (source && b.source !== source) continue;
    const i = Math.floor((Date.parse(b.hour) - from) / (per * HOUR));
    if (i < 0 || i >= count) continue;
    const bar = bars[i];
    if (!bar) continue;
    bar.events += b.events;
    if (b.level === "warn" || b.level === "error") bar.attention += b.events;
  }
  return bars;
}

/** "windows.security" as "Windows security". */
/** The words for a Configure logging item's outcome, and how loud it is. */
export const CONFIGURE_STATUS: Record<string, { label: string; tone: "ok" | "neutral" | "warn" | "danger" }> = {
  set: { label: "Set", tone: "ok" },
  "in place": { label: "Already in place", tone: "ok" },
  "managed elsewhere": { label: "Managed elsewhere", tone: "neutral" },
  "check only": { label: "Checked only", tone: "neutral" },
  skipped: { label: "Does not apply", tone: "neutral" },
  failed: { label: "Failed", tone: "danger" },
  "put back": { label: "Put back", tone: "neutral" },
  left: { label: "Left as it is", tone: "neutral" },
};

/** What the authentication log's file source is doing, in words. */
export const FILE_SOURCE_TEXT: Record<string, { label: string; tone: "ok" | "neutral" | "warn" }> = {
  reading: { label: "Reading the authentication log's file", tone: "ok" },
  not_needed: { label: "Not needed: the journal keeps the messages", tone: "neutral" },
  missing: { label: "No file to read", tone: "warn" },
};

export function collectedSourceName(source: string): string {
  const [family, ...rest] = source.split(".");
  const words = [family, ...rest].join(" ").replace(/[-_]/g, " ");
  return words.charAt(0).toUpperCase() + words.slice(1);
}

/**
 * The Windows channel a collected source reads, for opening an event on the computer; nothing for the sources that
 * read several channels or none (Linux's). The collector's own list (ADR-0060, Sources).
 */
export function collectedChannel(source: string): string | undefined {
  return {
    "windows.security": "Security",
    "windows.system": "System",
    "windows.application": "Application",
    "windows.defender": "Microsoft-Windows-Windows Defender/Operational",
    "windows.powershell": "Microsoft-Windows-PowerShell/Operational",
  }[source];
}

/** Windows' logon types, as the summary line says them. */
const LOGON_TYPES: Record<string, string> = {
  "2": "interactive",
  "3": "network",
  "4": "batch",
  "5": "service",
  "7": "unlock",
  "8": "network, clear text",
  "9": "new credentials",
  "10": "remote desktop",
  "11": "cached",
};

/** The first of a kind of event's fields that holds something. */
const pick = (f: Record<string, string> | undefined, ...names: string[]): string => {
  for (const n of names) if (f?.[n]) return f[n];
  return "";
};

/** "alice", or "CONTOSO\\alice" when the event names a domain. */
function who(f: Record<string, string> | undefined, user: string, domain: string): string {
  const name = pick(f, user);
  const dom = pick(f, domain);
  return name ? (dom && !name.endsWith("$") ? `${dom}\\${name}` : name) : "an account the event does not name";
}

const from = (f: Record<string, string> | undefined) => {
  const a = pick(f, "IpAddress", "SourceNetworkAddress", "addr");
  return a && a !== "-" ? ` from ${a}` : "";
};

const TEMPLATES: Record<string, (f: Record<string, string> | undefined) => string> = {
  "4624": (f) => `Sign-in by ${who(f, "TargetUserName", "TargetDomainName")}${from(f)}, type ${LOGON_TYPES[pick(f, "LogonType")] ?? (pick(f, "LogonType") || "unknown")}`,
  "4625": (f) => `Failed sign-in by ${who(f, "TargetUserName", "TargetDomainName")}${from(f)}`,
  "4634": (f) => `Sign-out of ${who(f, "TargetUserName", "TargetDomainName")}`,
  "4648": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} signed in with explicit credentials of ${who(f, "TargetUserName", "TargetDomainName")}`,
  "4672": (f) => `Special privileges for ${who(f, "SubjectUserName", "SubjectDomainName")}`,
  "4688": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} started ${pick(f, "NewProcessName") || "a process"}`,
  "4719": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} changed the audit policy`,
  "4720": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} created the account ${pick(f, "TargetUserName") || "(unnamed)"}`,
  "4722": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} enabled the account ${pick(f, "TargetUserName") || "(unnamed)"}`,
  "4725": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} disabled the account ${pick(f, "TargetUserName") || "(unnamed)"}`,
  "4726": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} deleted the account ${pick(f, "TargetUserName") || "(unnamed)"}`,
  "4728": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} added ${pick(f, "MemberName") || "a member"} to the group ${pick(f, "TargetUserName") || "(unnamed)"}`,
  "4732": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} added ${pick(f, "MemberName") || "a member"} to the group ${pick(f, "TargetUserName") || "(unnamed)"}`,
  "4740": (f) => `The account ${pick(f, "TargetUserName") || "(unnamed)"} was locked out${pick(f, "TargetDomainName") ? ` on ${pick(f, "TargetDomainName")}` : ""}`,
  "4756": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} added ${pick(f, "MemberName") || "a member"} to the group ${pick(f, "TargetUserName") || "(unnamed)"}`,
  "1102": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} cleared the Security log`,
  "104": (f) => `${who(f, "SubjectUserName", "SubjectDomainName")} cleared the ${pick(f, "Channel") || "System"} log`,
  "7045": (f) => `A service was installed: ${pick(f, "ServiceName") || "(unnamed)"}`,
  "4697": (f) => `A service was installed: ${pick(f, "ServiceName") || "(unnamed)"}`,
};

/**
 * One line for an event (ADR-0060, Searching and viewing): a template for the event IDs the console knows, such as
 * "Sign-in by alice from 10.0.0.5, type remote desktop", the event's own message for the rest. The line names only
 * fields everyone with log.view sees; every field shows when the event opens.
 */
export function eventSummary(e: Pick<CollectedLogEvent, "id" | "message" | "fields" | "source">): string {
  const t = e.id && e.source.startsWith("windows.") ? TEMPLATES[e.id] : undefined;
  return t ? t(e.fields) : e.message;
}
