import type { DeviceSoftwarePolicy, SoftwarePolicyAction, SoftwareSource } from "../../api/types";

export const SOURCES: { id: SoftwareSource; label: string }[] = [
  { id: "winget", label: "winget (Windows)" },
  { id: "choco", label: "Chocolatey (Windows)" },
  { id: "apt", label: "apt (Debian, Ubuntu)" },
  { id: "dnf", label: "dnf (RPM-based Linux)" },
];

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
};
