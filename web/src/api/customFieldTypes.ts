// Custom fields and CSV import (ADR-0066, slice 6).

export type FieldType = "text" | "number" | "date" | "boolean" | "choice" | "url";
export type FieldSubject = "organization" | "site" | "contact" | "asset";

export interface FieldDef {
  id: string;
  organizationId: string | null;
  /** Applies in every organization. */
  shared: boolean;
  subject: FieldSubject;
  assetKinds: string[];
  label: string;
  key: string;
  type: FieldType;
  choices: string[];
  required: boolean;
  position: number;
  canManage: boolean;
}

export interface FieldDefInput {
  subject: FieldSubject;
  assetKinds: string[];
  label: string;
  key: string;
  type: FieldType;
  choices: string[];
  required: boolean;
  position: number;
}

export interface FieldValue extends FieldDef {
  value: string | null;
}

export interface ImportRowError {
  row: number;
  column?: string;
  message: string;
}

export interface ImportResult {
  dryRun: boolean;
  applied: boolean;
  rows: number;
  created: number;
  updated: number;
  unchanged: number;
  errors: ImportRowError[];
}
