// The results of ADR-0131's two reads, as the server's activedirectory package decodes them.
import type { ProtectionLevel, UserRow } from "../types";

export interface ReportRow extends UserRow {
  kind: "user" | "computer" | "group";
  controller: boolean;
  createdAt: string | null;
  lastLogonAt: string | null;
  passwordLastSetAt: string | null;
  accountExpiresAt: string | null;
  protection: ProtectionLevel;
}

export interface Report {
  report: string;
  controller: string;
  days: number;
  items: ReportRow[];
  next: string | null;
}

export interface Lockout {
  at: string | null;
  sam: string;
  caller: string;
  account: UserRow | null;
}

export interface Lockouts {
  controller: string;
  pdcEmulator: string;
  isPdc: boolean;
  days: number;
  items: Lockout[];
  truncated: boolean;
  logStartsAt: string | null;
}
