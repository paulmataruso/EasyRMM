// Words and badges for alert policies and alerts (ADR-0019; disk health, ADR-0065).
import { OctagonAlert, Pause, Play, TriangleAlert } from "lucide-react";
import type { AlertEntry, AlertKind, AlertPolicy, AlertResolution, AlertSeverity, DiskCheck, LogDetection } from "../../api/types";
import { Badge, Button } from "../../components/ui";
import { useAlertFlash } from "../../lib/alertFlash";
import { formatDuration, plural } from "../../lib/format";

export const KIND_NAMES: Record<AlertKind, string> = {
  offline: "Device offline",
  cpu: "Processor use",
  memory: "Memory use",
  disk: "Disk use",
  disk_health: "Disk health",
  battery: "Battery wear",
  hardware_errors: "Hardware errors",
  raid_degraded: "RAID degraded",
  server_hardware: "Server hardware failing",
  warranty: "Warranty ending",
  os_support: "OS support ending",
  battery_falling: "Battery capacity falling",
  disk_wear_rising: "Disk wear rising",
  disk_errors_rising: "Disk errors rising",
  remote_down: "Remote access down",
  agent_silent: "EasyRMM agent silent",
  repair_failed: "Repair failed",
  agent_tamper: "Agent tampering",
  compliance_fix_failed: "Compliance fix failed",
  compliance_scan_stale: "Compliance results out of date",
  log_cleared: "Log cleared",
  patching_agent_missing: "EasyPatch agent missing",
  clock_skew: "Clock is wrong",
  log: "Log detection",
};

/** Alerts the server raises for a module's own events (not policy kinds): the certificate authority's backups (ADR-0103), time (ADR-0086) and scheduled tasks. */
const MODULE_KIND_NAMES: Record<string, string> = {
  ca_backup_failed: "CA backup or restore failed",
  ca_backup_overdue: "CA backup overdue",
  ca_backup_key_download: "CA backup with its key downloaded",
  ca_backup_password_shown: "CA backup password shown",
  ntp_clock_drift: "Clock drift",
  ntp_not_synced: "Clock not synchronized",
  task_failed: "Scheduled task failed",
};

/** The words for an alert's kind: a policy kind's, a module event's, or the kind itself when neither is known. */
export function kindName(kind: string): string {
  return KIND_NAMES[kind as AlertKind] ?? MODULE_KIND_NAMES[kind] ?? kind;
}

export const KINDS: AlertKind[] = ["offline", "cpu", "memory", "disk", "disk_health", "battery", "hardware_errors", "raid_degraded", "server_hardware", "warranty", "os_support", "battery_falling", "disk_wear_rising", "disk_errors_rising", "remote_down", "agent_silent", "log"];

/** The kinds that read the hardware history for a rise (ADR-0065, slice 6), and the kinds with a named thing (a disk or battery). */
export const DEGRADATION_KINDS: AlertKind[] = ["battery_falling", "disk_wear_rising", "disk_errors_rising"];
export function degradation(kind: AlertKind): { unit: string; window: string; max: number } {
  return DEGRADATION_UNITS[kind] ?? { unit: "", window: "", max: 100 };
}
const SUBJECT_KINDS: AlertKind[] = ["disk_health", "battery", "hardware_errors", "raid_degraded", "server_hardware", ...DEGRADATION_KINDS];

/** What a rising-kind policy counts, beside its field, and the window it looks over. */
const DEGRADATION_UNITS: Record<string, { unit: string; window: string; max: number }> = {
  battery_falling: { unit: "points of wear", window: "30 days", max: 100 },
  disk_wear_rising: { unit: "points of wear", window: "30 days", max: 100 },
  disk_errors_rising: { unit: "sectors and errors", window: "7 days", max: 1000 },
};

/** The detections a log policy names (ADR-0060, Detections; the server's logdetections package), in the order the
 * server lists them. counted ones open at a number of matches within some minutes; the rest open at the first match. */
export interface LogDetectionInfo {
  name: string;
  /** What an alert is about, as a sentence: "An event log was cleared". */
  what: string;
  /** What it matches, for the policy dialog and the alert's guide. */
  matches: string;
  severity: AlertSeverity;
  counted?: { threshold: number; minutes: number };
}

export const LOG_DETECTIONS: Record<LogDetection, LogDetectionInfo> = {
  log_cleared: {
    name: "Log cleared",
    what: "An event log was cleared",
    matches: "A Windows event log was cleared (Security 1102, System 104). Each clear opens its own alert.",
    severity: "critical",
  },
  audit_policy_changed: {
    name: "Audit policy changed",
    what: "The audit policy was changed",
    matches: "The audit policy changed (Windows 4719, auditd CONFIG_CHANGE). Changes EasyRMM made itself are shown in the logs and open no alert.",
    severity: "warning",
  },
  malware_found: {
    name: "Malware found",
    what: "Malware was found",
    matches: "Microsoft Defender found or acted on malware (1006, 1015, 1116, 1117), or ClamAV or Defender for Endpoint on Linux found a threat.",
    severity: "critical",
  },
  protection_off: {
    name: "Protection turned off",
    what: "Defender protection was turned off",
    matches: "Microsoft Defender's protection was turned off or its settings weakened (5001, 5010, 5012). Changes EasyRMM made itself open no alert.",
    severity: "critical",
  },
  tamper_blocked: {
    name: "Tamper Protection blocked a change",
    what: "Tamper Protection blocked a change",
    matches: "Something tried to change a setting Tamper Protection guards (Defender 5013).",
    severity: "warning",
  },
  privileged_group: {
    name: "Privileged group changed",
    what: "A member was added to a privileged group",
    matches: "Someone was added to Administrators, Domain Admins, Enterprise Admins or Schema Admins (4728, 4732, 4756), or to sudo or wheel on Linux.",
    severity: "warning",
  },
  failed_signins: {
    name: "Failed sign-ins",
    what: "Failed sign-ins",
    matches: "Failed sign-ins on one computer (Windows 4625, SSH failures): the alert opens when this many happen within the minutes set.",
    severity: "warning",
    counted: { threshold: 20, minutes: 10 },
  },
  sudo_refused: {
    name: "Sudo refused",
    what: "sudo refused a command",
    matches: "sudo refused a command or a user.",
    severity: "warning",
  },
  account_created: {
    name: "Account created",
    what: "An account was created",
    matches: "A user account was created (4720, auditd ADD_USER).",
    severity: "warning",
  },
  account_locked: {
    name: "Account locked out",
    what: "An account was locked out",
    matches: "An account was locked out (4740).",
    severity: "warning",
  },
  service_installed: {
    name: "Service installed",
    what: "A service was installed",
    matches: "A service was installed (7045, 4697). Software installs do this too.",
    severity: "warning",
  },
};

export const LOG_DETECTION_KEYS = Object.keys(LOG_DETECTIONS) as LogDetection[];

/** A log alert's or policy's detection, when the name is one this console knows. */
export function logDetection(name: string | null | undefined): LogDetectionInfo | undefined {
  return name ? LOG_DETECTIONS[name as LogDetection] : undefined;
}

/** A disk health policy's checks, in words. */
export const CHECK_NAMES: Record<DiskCheck, string> = {
  failing: "Disk failing",
  errors: "Reallocated sectors and media errors",
  pending: "Pending and uncorrectable sectors",
  wear: "Wear",
  temperature: "Temperature",
};

export const CHECKS: DiskCheck[] = ["failing", "errors", "pending", "wear", "temperature"];

/** Limits the server enforces (monitoring/policies.go). Disks are read every 30 minutes (diskMinutes, which the checks
 * other than temperature take), so a temperature check watches at least two readings' worth. */
export const POLICY_LIMITS = { name: 200, description: 2000, maxMinutes: 1440, minOfflineMinutes: 3, diskMinutes: 30, minTemperatureMinutes: 60 };

/** "15 minutes", "1 hour", "90 minutes". */
export function formatMinutes(m: number): string {
  if (m >= 60 && m % 60 === 0) return plural(m / 60, "hour");
  return plural(m, "minute");
}

type Condition = Pick<AlertPolicy, "kind" | "threshold" | "minutes"> & { checkName?: DiskCheck | LogDetection | null };

/** "Processor at 95% or more for 15 minutes", "No check-in for 15 minutes", "A disk's own verdict is failing". */
export function conditionText(c: Condition): string {
  const span = formatMinutes(c.minutes);
  const at = `${c.threshold ?? 0}% or more`;
  switch (c.kind) {
    case "offline":
      return `No check-in for ${span}`;
    case "cpu":
      return `Processor at ${at} for ${span}`;
    case "memory":
      return `Memory at ${at} for ${span}`;
    case "disk":
      return `A disk ${c.threshold ?? 0}% full or more for ${span}`;
    case "disk_health":
      return diskCondition(c, span);
    case "battery":
      return `A battery that has lost ${c.threshold ?? 0}% or more of its design capacity`;
    case "hardware_errors":
      return `${(c.threshold ?? 0).toLocaleString()} or more uncorrected hardware errors`;
    case "raid_degraded":
      return `${(c.threshold ?? 1).toLocaleString()} or more RAID arrays, virtual drives or drives failing`;
    case "server_hardware":
      return `${(c.threshold ?? 1).toLocaleString()} or more power supplies, fans, temperatures, memory modules, batteries or storage controllers failing at the management controller`;
    case "warranty":
      return `A warranty that ends within ${(c.threshold ?? 0).toLocaleString()} days, or has ended`;
    case "os_support":
      return `Operating system support that ends within ${(c.threshold ?? 0).toLocaleString()} days, or has ended`;
    case "battery_falling":
      return `A battery whose wear rose ${c.threshold ?? 0} points or more in 30 days`;
    case "disk_wear_rising":
      return `A disk whose used endurance rose ${c.threshold ?? 0} points or more in 30 days`;
    case "disk_errors_rising":
      return `A disk with ${(c.threshold ?? 0).toLocaleString()} or more new reallocated sectors and media errors in 7 days`;
    case "remote_down":
      return `MeshAgent not connected to MeshCentral for ${span}, while the EasyRMM agent checks in`;
    case "agent_silent":
      return `No EasyRMM check-in for ${span}, while MeshAgent is connected`;
    case "repair_failed":
      return "An automatic repair ended with the agent still broken";
    case "agent_tamper":
      return "Someone stopped, disabled, removed or undid the protection of the Windows agent, or tried to uninstall it without the code";
    case "compliance_fix_failed":
      return "A compliance fix was made and the control still does not meet";
    case "compliance_scan_stale":
      return "A computer's newest compliance result is past the organization's freshness window";
    case "log_cleared":
      return "An event log was cleared through EasyRMM";
    case "patching_agent_missing":
      return "A device has stayed without its linked EasyPatch agent past the grace period";
    case "clock_skew":
      return "The server refuses the device's requests because its clock is more than five minutes from the server's";
    case "log": {
      const d = logDetection(c.checkName);
      if (!d) return "A log detection";
      return d.counted ? `${d.what}: at least ${(c.threshold ?? d.counted.threshold).toLocaleString()} within ${span}` : `${d.what}, seen in the collected logs`;
    }
    default:
      // A kind a newer server knows.
      return String(c.kind);
  }
}

function diskCondition(c: Condition, span: string): string {
  const n = c.threshold ?? 0;
  switch (c.checkName) {
    case "failing":
      return "A disk's own verdict is failing";
    case "errors":
      return `A disk with ${n.toLocaleString()} or more reallocated sectors and media errors`;
    case "pending":
      return `A disk with ${n.toLocaleString()} or more pending and uncorrectable sectors`;
    case "wear":
      return `A disk with ${n}% or more of its rated endurance used`;
    case "temperature":
      return c.threshold === null ? `A disk at or over its own temperature limit for ${span}` : `A disk at ${n} °C or more for ${span}`;
    default:
      return c.checkName ? `Disk health: ${c.checkName}` : "Disk health";
  }
}

/** The latest reading behind an alert: "97%", "Offline 2 h 5 min", or for disk health the count, wear or temperature. */
export function valueText(a: Pick<AlertEntry, "kind" | "lastValue"> & { checkName?: DiskCheck | LogDetection | null }): string {
  const v = Math.round(a.lastValue);
  if (a.kind === "offline") return `Offline ${formatDuration(a.lastValue * 60)}`;
  if (a.kind === "remote_down") return `Not connected ${formatDuration(a.lastValue * 60)}`;
  if (a.kind === "agent_silent") return `Silent ${formatDuration(a.lastValue * 60)}`;
  if (a.kind === "repair_failed") return "Repair failed";
  if (a.kind === "agent_tamper") return "Tampered with";
  if (a.kind === "compliance_fix_failed") return "Fix failed";
  if (a.kind === "log_cleared") return "Cleared";
  if (a.kind === "patching_agent_missing") return `Missing ${formatDuration(a.lastValue * 3600)}`;
  if (a.kind === "clock_skew" || (a.kind as string) === "ntp_clock_drift") return `Off by ${formatDuration(a.lastValue)}`;
  if (a.kind === "log") return plural(v, "match", "matches");
  if (a.kind === "compliance_scan_stale") return `${v.toLocaleString()} days old`;
  if (a.kind === "warranty" || a.kind === "os_support") return v < 0 ? `Ended ${plural(-v, "day")} ago` : `${plural(v, "day")} left`;
  if (a.kind === "battery") return `${v}% worn`;
  if (a.kind === "hardware_errors") return plural(v, "error");
  if (a.kind === "raid_degraded" || a.kind === "server_hardware") return `${v.toLocaleString()} failing`;
  if (a.kind === "battery_falling" || a.kind === "disk_wear_rising") return `+${v} points`;
  if (a.kind === "disk_errors_rising") return `+${v.toLocaleString()} errors`;
  if (a.kind !== "disk_health") return `${v}%`;
  switch (a.checkName) {
    case "failing":
      return v >= 1 ? "Failing" : "Not failing";
    case "errors":
      return plural(v, "error");
    case "pending":
      return plural(v, "sector");
    case "wear":
      return `${v}% used`;
    case "temperature":
      return `${v} °C`;
    default:
      return v.toLocaleString();
  }
}

/** Checks whose counts only rise: their alerts clear only when the threshold is raised or the disk is replaced, and
 * resolving one by hand while the count holds opens it again (ADR-0065, "Alerts"). */
const RISING: DiskCheck[] = ["errors", "wear"];

/** Advice on an active disk alert whose count only rises: acknowledge it rather than resolve it. */
export function risingHint(a: Pick<AlertEntry, "kind" | "checkName" | "status">): string | null {
  if (a.kind !== "disk_health" || a.status === "resolved" || !a.checkName || !RISING.includes(a.checkName as DiskCheck)) return null;
  return a.checkName === "wear"
    ? "Wear only rises: acknowledge this alert rather than resolve it, or it opens again within a minute. It resolves when the disk is replaced or the policy's threshold is raised."
    : "This count only rises: acknowledge this alert rather than resolve it, or it opens again within a minute. It resolves when the disk is replaced or the policy's threshold is raised.";
}

export const RESOLUTIONS: Record<AlertResolution, string> = {
  cleared: "Condition cleared",
  manual: "Resolved",
  not_covered: "Device left the policy's scope",
  policy_off: "Policy turned off",
  policy_changed: "Policy changed",
  policy_deleted: "Policy deleted",
  subject_gone: "The disk is gone: missing from the device's disk readings for 14 days",
  expired: "No match for 7 days",
  module_off: "Module turned off",
  role_removed: "Role removed from the device",
  not_applicable: "No longer applies",
  suppressed: "Suppressed",
  uninstalled: "Agent uninstalled",
};

/** Why and by whom an alert was resolved. */
export function resolutionText(a: Pick<AlertEntry, "resolution" | "resolvedBy">): string {
  if (!a.resolution) return "Resolved";
  if (a.resolution === "manual") return a.resolvedBy ? `Resolved by ${a.resolvedBy}` : "Resolved by hand";
  if (a.resolution === "suppressed" && a.resolvedBy) return `Suppressed by ${a.resolvedBy}`;
  return RESOLUTIONS[a.resolution] ?? a.resolution;
}

/** Which devices a policy covers. */
export function policyScope(p: Pick<AlertPolicy, "level" | "organizationName" | "siteName">): string {
  if (p.level === "shared") return "Every device";
  if (p.level === "organization") return p.organizationName ?? "Organization";
  return `${p.organizationName ?? "Organization"} / ${p.siteName ?? "Site"}`;
}

export function SeverityBadge({ severity }: { severity: AlertSeverity }) {
  return severity === "critical" ? (
    <Badge tone="danger" icon={<OctagonAlert className="size-3" aria-hidden />}>
      Critical
    </Badge>
  ) : (
    <Badge tone="warn" icon={<TriangleAlert className="size-3" aria-hidden />}>
      Warning
    </Badge>
  );
}

/** How many alerts are active, beside a list's title and pulsing with them; "100+" past the first page. */
export function ActiveCount({ count, more = false }: { count: number; more?: boolean }) {
  const label = more ? `More than ${plural(count, "active alert")}` : plural(count, "active alert");
  return (
    <span
      title={label}
      className="alert-active-pulse alert-active-pulse--filled min-w-5 rounded-full px-1.5 text-center text-xs leading-5 font-semibold tabular-nums"
    >
      {count.toLocaleString()}
      {more && "+"}{" "}
      <span className="sr-only">active</span>
    </span>
  );
}

/** Stops the pulse of active alerts in this browser, or starts it again (lib/alertFlash.ts). */
export function AlertFlashToggle() {
  const [on, set] = useAlertFlash();
  return (
    <Button
      size="sm"
      variant="ghost"
      icon={on ? <Pause className="size-3.5" aria-hidden /> : <Play className="size-3.5" aria-hidden />}
      title={on ? "Hold active alerts in steady red, in this browser" : "Pulse active alerts in red again, in this browser"}
      onClick={() => set(!on)}
    >
      {on ? "Stop flashing" : "Flash active alerts"}
    </Button>
  );
}

/** A disk alert's disk and what holds on it: "PhysicalDrive1 · Samsung SSD 870 EVO 1TB", "Pending sectors 8". */
export function DiskSubject({ alert: a, className }: { alert: Pick<AlertEntry, "kind" | "subjectLabel" | "detail">; className?: string }) {
  if ((!SUBJECT_KINDS.includes(a.kind) && a.kind !== "log") || (!a.subjectLabel && !a.detail)) return null;
  return (
    <p className={className}>
      {a.subjectLabel && <span className="block text-xs font-medium text-fg">{a.subjectLabel}</span>}
      {a.detail && <span className="block text-xs text-muted">{a.detail}</span>}
    </p>
  );
}
