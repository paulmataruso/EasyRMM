import type { PolicySettings } from "./types";

type NumberKey = { [K in keyof PolicySettings]: PolicySettings[K] extends number ? K : never }[keyof PolicySettings];
type BoolKey = Exclude<keyof PolicySettings, NumberKey>;

/** Every setting of a policy, in the order it is shown, with the range the server accepts. */
export const SETTINGS: ({ key: NumberKey; label: string; max: number; hint?: string } | { key: BoolKey; label: string })[] = [
  { key: "minLength", label: "Shortest password (characters)", max: 255 },
  { key: "complexity", label: "Must mix kinds of characters" },
  { key: "historyCount", label: "Earlier passwords that cannot be reused", max: 1024 },
  { key: "minAgeDays", label: "Days before it can be changed again", max: 998 },
  { key: "maxAgeDays", label: "Days until it expires", max: 999, hint: "0: never expires." },
  { key: "reversibleEncryption", label: "Stored so that it can be read back (not safe)" },
  { key: "lockoutThreshold", label: "Failed sign-ins before lockout", max: 999, hint: "0: never locked out." },
  { key: "lockoutDurationMinutes", label: "Minutes an account stays locked", max: 99999, hint: "0: until someone unlocks it." },
  { key: "lockoutObservationMinutes", label: "Minutes in which failed sign-ins are counted", max: 99999 },
];

/** A setting's value in words. */
export function settingText(key: keyof PolicySettings, s: PolicySettings): string {
  const v = s[key];
  if (typeof v === "boolean") return v ? "Yes" : "No";
  if (key === "maxAgeDays" && v === 0) return "Never expires";
  if (key === "lockoutThreshold" && v === 0) return "Never locked out";
  if (key === "lockoutDurationMinutes" && v === 0) return "Until someone unlocks it";
  return String(v);
}

/** The policy in one line. */
export function summary(s: PolicySettings): string {
  return [
    `at least ${s.minLength} characters`,
    ...(s.complexity ? ["complexity on"] : []),
    s.maxAgeDays > 0 ? `expires after ${s.maxAgeDays} days` : "never expires",
    s.lockoutThreshold > 0 ? `locks out after ${s.lockoutThreshold} failed sign-ins` : "no lockout",
  ].join(", ");
}

/** The settings alone, without whatever else the object carries. */
export function settingsOf(s: PolicySettings): PolicySettings {
  return Object.fromEntries(SETTINGS.map(({ key }) => [key, s[key]])) as unknown as PolicySettings;
}

/** A form's values: numbers are kept as typed. */
export type Draft = Record<keyof PolicySettings, string | boolean>;

export const toDraft = (s: PolicySettings): Draft =>
  Object.fromEntries(SETTINGS.map(({ key }) => [key, typeof s[key] === "boolean" ? s[key] : String(s[key])])) as Draft;

/** The settings a draft describes, or why it cannot be sent. The server checks the same again. */
export function fromDraft(d: Draft): { settings: PolicySettings } | { problem: string } {
  const out: Record<string, number | boolean> = {};
  for (const f of SETTINGS) {
    const v = d[f.key];
    if (!("max" in f)) {
      out[f.key] = v === true;
      continue;
    }
    if (typeof v !== "string" || !/^\d+$/.test(v) || Number(v) > f.max) return { problem: `${f.label}: a whole number from 0 to ${f.max}.` };
    out[f.key] = Number(v);
  }
  const s = out as unknown as PolicySettings;
  if (s.lockoutDurationMinutes > 0 && s.lockoutObservationMinutes > s.lockoutDurationMinutes)
    return { problem: "The time in which failed sign-ins are counted cannot be longer than the lockout itself." };
  if (s.lockoutThreshold > 0 && s.lockoutObservationMinutes === 0) return { problem: "Give the time in which failed sign-ins are counted." };
  if (s.maxAgeDays > 0 && s.minAgeDays >= s.maxAgeDays) return { problem: "The days before it can be changed again must be fewer than the days until it expires." };
  return { settings: s };
}

/** What a new policy starts from. */
export const NEW_POLICY: PolicySettings = {
  minLength: 14,
  complexity: true,
  historyCount: 24,
  minAgeDays: 1,
  maxAgeDays: 0,
  reversibleEncryption: false,
  lockoutThreshold: 5,
  lockoutDurationMinutes: 30,
  lockoutObservationMinutes: 30,
};
