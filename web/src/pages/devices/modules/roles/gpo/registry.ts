// Registry-based settings (ADR-0083 section 3): the types the cmdlets write and the checks the console makes before it asks.
// The server checks the same things; this only saves a round trip.

export const REG_TYPES = ["String", "ExpandString", "DWord", "QWord", "Binary", "MultiString"] as const;
export type RegType = (typeof REG_TYPES)[number];

export const REG_TYPE_HELP: Record<RegType, string> = {
  String: "Text",
  ExpandString: "Text with %variables% the computer fills in",
  DWord: "A whole number from 0 to 4294967295",
  QWord: "A whole number from 0 to 18446744073709551615",
  Binary: "Hexadecimal pairs, for example 0A1B",
  MultiString: "A list of text values, one per line",
};

export type RegScope = "computer" | "user";
export type PrefAction = "Create" | "Replace" | "Update" | "Delete";

export const PREF_ACTION_HELP: Record<PrefAction, string> = {
  Create: "Create: add the value if it is not there",
  Replace: "Replace: delete and recreate the value",
  Update: "Update: change the value, create it if needed",
  Delete: "Delete: remove the value from computers",
};

export interface RegEntry {
  key: string;
  name: string;
  type: string;
  value: string;
  state: string;
}

export interface RegList {
  scope: RegScope;
  key: string;
  entries: RegEntry[];
  truncated: boolean;
}

export const HIVE: Record<RegScope, string> = { computer: "HKLM", user: "HKCU" };

/** Why a key cannot be used, or "". A computer setting is under HKLM and a user setting under HKCU. */
export function registryKeyError(scope: RegScope, key: string): string {
  const k = key.trim();
  if (!k.startsWith(`${HIVE[scope]}\\`)) return `A ${scope} setting is under ${HIVE[scope]}\\ (for example ${HIVE[scope]}\\Software\\Policies\\...).`;
  const parts = k.split("\\");
  if (parts.some((p) => p === "")) return "A key has no empty parts.";
  if (parts.length > 17) return "A key can be 16 levels deep at most.";
  if (/[/<>|"*?:]/.test(k)) return 'A key cannot hold / < > | " * ? or :.';
  if (parts.slice(1).some((p) => p.length > 255)) return "A part of a key is at most 255 characters.";
  return "";
}

/** Why a value name cannot be used, or "". */
export function registryNameError(name: string): string {
  if (name.trim() === "") return "Give the value's name.";
  if (/[\\/<>|"*?]/.test(name)) return 'A name cannot hold \\ / < > | " * or ?.';
  return "";
}

/** Why a value does not suit its type, or "". A multi-string is the lines of the box. */
export function registryValueError(type: RegType, value: string): string {
  switch (type) {
    case "DWord":
      return /^\d+$/.test(value) && BigInt(value) <= 4294967295n ? "" : "A DWord is a whole number from 0 to 4294967295.";
    case "QWord":
      return /^\d+$/.test(value) && BigInt(value) <= 18446744073709551615n ? "" : "A QWord is a whole number from 0 to 18446744073709551615.";
    case "Binary":
      return /^([0-9a-fA-F]{2})*$/.test(value) ? "" : "Binary data is hexadecimal pairs, for example 0A1B.";
    case "MultiString": {
      const items = multiItems(value);
      if (items.some((i) => i.includes("|"))) return "A list item cannot hold |.";
      return "";
    }
    default:
      return value.length > 2000 ? "The value is at most 2000 characters." : "";
  }
}

/** The lines of a multi-string box, without the empty ones. */
export function multiItems(text: string): string[] {
  return text.split(/\r?\n/).filter((l) => l !== "");
}

/** What the server is sent for a value: a multi-string is its items joined by "|". */
export function wireValue(type: RegType, value: string): string {
  return type === "MultiString" ? multiItems(value).join("|") : value;
}

/** A listed value as the box shows it: a multi-string's items on their own lines. */
export function boxValue(type: string, value: string): string {
  return type === "MultiString" ? value.split("|").join("\n") : value;
}
