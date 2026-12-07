import type { DeviceSoftwarePolicy, SoftwarePolicyAction, SoftwareSource } from "../../api/types";

/** The largest private package, in bytes (ADR-0092). */
export const MAX_PACKAGE_BYTES = 500 * 1024 * 1024;

/** The file extensions a private package may have. */
export const PACKAGE_EXTENSIONS = [".msi", ".exe", ".deb", ".rpm"];

export function hasPackageExtension(name: string): boolean {
  const lower = name.toLowerCase();
  return PACKAGE_EXTENSIONS.some((e) => lower.endsWith(e));
}

/** A size such as "12.4 MB". */
export function formatBytes(n: number): string {
  if (n < 1024) return `${n} B`;
  const units = ["KB", "MB", "GB"];
  let v = n / 1024;
  let i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return `${v >= 100 ? v.toFixed(0) : v.toFixed(1)} ${units[i]}`;
}

/** Why a file cannot be uploaded as a private package, or null. */
export function packageFileProblem(file: { name: string; size: number }): string | null {
  if (!hasPackageExtension(file.name)) return "Choose an .msi, .exe, .deb or .rpm file.";
  if (file.size === 0) return "The file is empty.";
  if (file.size > MAX_PACKAGE_BYTES) return "The file is larger than 500 MB.";
  return null;
}

export const SOURCES: { id: SoftwareSource; label: string }[] = [
  { id: "winget", label: "winget (Windows)" },
  { id: "choco", label: "Chocolatey (Windows)" },
  { id: "apt", label: "apt (Debian, Ubuntu)" },
  { id: "dnf", label: "dnf (RPM-based Linux)" },
  { id: "private", label: "Private package (uploaded)" },
  { id: "office", label: "Microsoft Office (Windows)" },
];

/** The sources an entry can be added with; a private package is uploaded instead. */
export const ADD_SOURCES = SOURCES.filter((s) => s.id !== "private");

export const ACTIONS: { id: SoftwarePolicyAction; label: string }[] = [
  { id: "install", label: "Install" },
  { id: "update", label: "Update" },
  { id: "remove", label: "Remove" },
];

export function sourceLabel(s: SoftwareSource): string {
  return SOURCES.find((x) => x.id === s)?.label ?? s;
}

export function actionLabel(a: SoftwarePolicyAction): string {
  return ACTIONS.find((x) => x.id === a)?.label ?? a;
}

export const STATUS_TEXT: Record<DeviceSoftwarePolicy["status"], { label: string; tone: "ok" | "warn" | "neutral" | "info" }> = {
  compliant: { label: "Compliant", tone: "ok" },
  pending: { label: "Needs applying", tone: "warn" },
  unknown: { label: "Updates on apply", tone: "info" },
  disabled: { label: "Off", tone: "neutral" },
  blocked: { label: "Blocked", tone: "warn" },
};
