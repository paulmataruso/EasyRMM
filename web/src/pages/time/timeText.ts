import type { NtpBulkResult, NtpFleetDevice, NtpScope, NtpStatusKey, NtpVerdict } from "../../api/ntp";
import type { Tone } from "../../components/ui";
import { formatDuration, plural } from "../../lib/format";

/** The words and badge for how a computer stands against its time policy. */
export const STATUS: Record<NtpStatusKey, { label: string; tone: Tone }> = {
  none: { label: "No policy", tone: "neutral" },
  unknown: { label: "Not read yet", tone: "neutral" },
  compliant: { label: "In step", tone: "ok" },
  drift: { label: "Differs", tone: "warn" },
  blocked: { label: "Needs a decision", tone: "warn" },
  failing: { label: "Did not take", tone: "danger" },
};

export const SCOPE_NAME: Record<NtpScope | "", string> = {
  "": "",
  organization: "Organization",
  site: "Site",
  group: "Group",
  device: "This computer",
};

/** What differs, or why the server leaves it, in a sentence for the table and the computer's page. */
export function verdictText(v: NtpVerdict, attempts = 0): string {
  const parts: string[] = [];
  if (v.needZone) parts.push("time zone");
  if (v.needServers) parts.push("time servers");
  switch (v.status) {
    case "drift":
      return `${capitalize(parts.join(" and "))} differ from the policy. The server sets them within ten minutes.`;
    case "failing":
      return `${capitalize(parts.join(" and ") || "The settings")} still differ after ${plural(attempts, "try", "tries")}. Check the computer, then press Apply now.`;
    case "blocked":
      return v.skip === "domain"
        ? "A domain member takes its time from the domain. Confirm a manual source in the policy to set one here anyway."
        : "This computer runs no chrony or systemd-timesyncd, so EasyRMM does not set its time servers.";
    case "unknown":
      return "The computer's time has not been read yet.";
    case "compliant":
      return "Matches the policy.";
    default:
      return "";
  }
}

function capitalize(s: string): string {
  return s ? s[0]!.toUpperCase() + s.slice(1) : s;
}

/** The offset in words: "12 ms", "3.4 s", or a dash when the computer reports none. */
export function offsetText(ms: number | null): string {
  if (ms === null || ms === undefined) return "—";
  const a = Math.abs(ms);
  if (a < 1000) return `${a < 10 ? a.toFixed(1) : Math.round(a)} ms`;
  if (a < 120_000) return `${(a / 1000).toFixed(1)} s`;
  return formatDuration(a / 1000);
}

/** A computer whose clock the server refused lately: shown first, with how far off it is. */
export function skewText(d: Pick<NtpFleetDevice, "skew">, now = Date.now()): string | null {
  if (!d.skew) return null;
  if (now - new Date(d.skew.lastAt).getTime() > 60 * 60_000) return null;
  const s = Math.abs(d.skew.seconds);
  const dir = d.skew.seconds < 0 ? "behind" : "ahead of";
  return `Clock ${formatDuration(s)} ${dir} the server's; ${plural(d.skew.refusals, "request")} refused`;
}

/** What a bulk apply or read did, in a sentence for a toast. */
export function bulkText(verb: string, r: NtpBulkResult): string {
  const skipped = Object.entries(r.skipped)
    .map(([why, n]) => `${n} ${SKIP[why] ?? why}`)
    .join(", ");
  return `${verb} on ${plural(r.started, "computer")}${skipped ? ` (${skipped})` : ""}.`;
}

const SKIP: Record<string, string> = {
  offline: "offline",
  fresh: "just read",
  not_allowed: "not allowed for you",
  refused: "refused",
  in_step: "already in step",
  domain: "left to a person (domain)",
  unsupported: "with no supported time service",
  no_policy: "without a policy",
};
