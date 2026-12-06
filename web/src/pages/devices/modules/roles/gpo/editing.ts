// The typed editors of settings no cmdlet edits (ADR-0083 section 4): the shapes the server's edit routes answer and accept, and the
// sending of a planned edit to the controller in pieces.

import { api } from "../../../../../api/client";
import { failureText, runWinmod } from "../../winmod";
import { MODULE } from "./gpoText";
import type { GpoVersion } from "./types";

export type Area = "security" | "audit" | "scripts" | "preferences" | "firewall" | "redirection";

export interface Versions {
  computer: GpoVersion;
  user: GpoVersion;
}

export interface SecuritySetting {
  id: string;
  group: string;
  label: string;
  help?: string;
  kind: "int" | "bool" | "enum" | "text" | "principals";
  unit?: string;
  min?: number;
  max?: number;
  /** An int must be a multiple of this (an event log's size is in blocks of 64 KB). */
  step?: number;
  options?: { value: number; label: string }[];
  value: number | string | string[] | null;
  present: boolean;
}

export interface RestrictedGroup {
  group: string;
  members: string[];
  memberOf: string[];
  hasMembers: boolean;
  hasMemberOf: boolean;
}

export interface ServiceSetting {
  name: string;
  startup: number;
  sddl: string;
}

export interface Permission {
  kind: "registry" | "file";
  path: string;
  mode: number;
  sddl: string;
}

export interface SecurityModel {
  versions: Versions;
  hasFile: boolean;
  settings: SecuritySetting[];
  groups: RestrictedGroup[];
  services: ServiceSetting[];
  permissions: Permission[];
  wellKnown: { sid: string; name: string }[];
}

export interface AuditItem {
  category: string;
  name: string;
  guid: string;
  value: number | null;
}

export interface AuditModel {
  versions: Versions;
  hasFile: boolean;
  items: AuditItem[];
}

export interface ScriptRow {
  cmd: string;
  params: string;
  powershell: boolean;
  inGpo: boolean;
  body: string | null;
}

export interface ScriptKindModel {
  kind: "Startup" | "Shutdown" | "Logon" | "Logoff";
  side: "Machine" | "User";
  entries: ScriptRow[];
}

export interface ScriptsModel {
  versions: Versions;
  kinds: ScriptKindModel[];
}

export interface EditRequest {
  gpoId: string;
  area: Area;
  security?: {
    settings?: { id: string; value?: unknown; remove?: boolean }[];
    groups?: { group: string; remove?: boolean; members?: string[]; memberOf?: string[]; hasMembers?: boolean; hasMemberOf?: boolean }[];
    services?: { name: string; startup?: number; remove?: boolean }[];
    permissions?: { kind: string; path: string; mode?: number; sddl?: string; remove?: boolean }[];
  };
  audit?: { guid: string; value: number | null }[];
  scripts?: { kind: string; entries: { cmd: string; params: string; powershell: boolean; body?: string }[] }[];
  preferences?: { file: string; ops: Record<string, unknown>[] }[];
  firewall?: { name: string; remove?: boolean; fields: Record<string, string | boolean> }[];
  redirection?: Record<string, unknown>[];
}

export interface DiffLine {
  file: string;
  op: string;
  text: string;
}

export interface EditPlan {
  transferId: string;
  parts: number;
  zipSha256: string;
  summary: string;
  diff: DiffLine[];
  versions: Versions;
  area: Area;
}

export const STARTUP_LABEL: Record<number, string> = { 2: "Automatic", 3: "Manual", 4: "Disabled" };
export const AUDIT_LABEL = ["No auditing", "Success", "Failure", "Success and Failure"];

/** What a typed setting's value reads as in a table. */
export function valueText(s: SecuritySetting, names: Record<string, string>): string {
  if (!s.present || s.value === null) return "Not configured";
  switch (s.kind) {
    case "principals": {
      const list = s.value as string[];
      return list.length === 0 ? "No one" : list.map((p) => names[p.replace(/^\*/, "")] ?? p.replace(/^\*/, "")).join(", ");
    }
    case "enum":
      return s.options?.find((o) => o.value === s.value)?.label ?? String(s.value);
    case "bool":
      return s.value === 1 ? "Enabled" : "Disabled";
    case "int":
      return `${s.value}${s.unit ? ` ${s.unit}` : ""}`;
    default:
      return String(s.value);
  }
}

/** Sends a planned edit to the controller in pieces, one controller job each, before the edit itself is run. */
export async function stagePlan(deviceId: string, transferId: string, parts: number): Promise<void> {
  for (let i = 0; i < parts; i++) {
    const c = await api.get<{ index: number; count: number; chunk: string }>(`/devices/${deviceId}/gpo/edit/plans/${transferId}/chunks/${i}`);
    const out = await runWinmod(deviceId, `${MODULE}.edit_stage`, { transferId, index: c.index, count: c.count, chunk: c.chunk });
    if (out.failure) throw new Error(failureText(out.failure));
    if (out.lost) throw new Error(out.lost);
  }
}
