import type { Lockout, ReportRow } from "./types";

/** The column of dates a report is about. */
type DateColumn = { label: string; of: (r: ReportRow) => string | null };
const lastSignIn: DateColumn = { label: "Last sign-in", of: (r) => r.lastLogonAt };
const created: DateColumn = { label: "Created", of: (r) => r.createdAt };
const passwordSet: DateColumn = { label: "Password set", of: (r) => r.passwordLastSetAt };
const expires: DateColumn = { label: "Expires", of: (r) => r.accountExpiresAt };

export interface ReportKind {
  id: string;
  label: string;
  about: string;
  date: DateColumn;
  /** The choices of days, and the one it starts with. */
  days?: { choices: number[]; initial: number; label: string };
}

const LAG = "The directory records a sign-in only about every 14 days, so a date can be up to 14 days behind.";
const STALE = { choices: [30, 60, 90, 180, 365], initial: 90, label: "No sign-in for" };

export const LOCKOUTS = "lockouts";

export const REPORTS: ReportKind[] = [
  { id: "stale_users", label: "Users who stopped signing in", about: `Enabled users. ${LAG}`, date: lastSignIn, days: STALE },
  { id: "stale_computers", label: "Computers that stopped signing in", about: `Enabled computer accounts. ${LAG}`, date: lastSignIn, days: STALE },
  { id: "never_logged_on", label: "Never signed in", about: "Users with no recorded sign-in, disabled ones included.", date: created },
  { id: "password_never_expires", label: "Password never expires", about: "Users whose password is set to never expire.", date: passwordSet },
  { id: "password_not_required", label: "Password not required", about: "Users the domain would accept with an empty password.", date: passwordSet },
  { id: "disabled", label: "Disabled accounts", about: "Disabled users and computers.", date: lastSignIn },
  {
    id: "expiring",
    label: "Accounts expiring soon",
    about: "Users whose account ends within the time chosen.",
    date: expires,
    days: { choices: [7, 14, 30, 60, 90], initial: 30, label: "Expiring within" },
  },
  { id: "empty_groups", label: "Empty groups", about: "Groups with no members. Built-in groups are left out.", date: created },
  { id: "locked_out", label: "Locked out now", about: "Users who cannot sign in because of failed attempts.", date: lastSignIn },
  {
    id: LOCKOUTS,
    label: "Recent lockouts",
    about: "Lockouts are recorded in the Security log of the PDC emulator, the newest first.",
    date: lastSignIn,
    days: { choices: [1, 7, 30, 90], initial: 7, label: "In the last" },
  },
];

// A cell a spreadsheet would run as a formula is written as text, as the server's CSV files do.
const cell = (v: string) => `"${(/^[=+\-@\t\r]/.test(v) ? `'${v}` : v).replaceAll('"', '""')}"`;
/** CSV with a byte-order mark, so that a spreadsheet reads names with accents. */
export const toCsv = (header: string[], rows: string[][]) => `\ufeff${[header, ...rows].map((r) => r.map(cell).join(",")).join("\r\n")}\r\n`;

const state = (u: { enabled: boolean; lockedOut: boolean; passwordExpired: boolean }) =>
  [u.enabled ? "Enabled" : "Disabled", u.lockedOut && "Locked out", u.passwordExpired && "Password expired"].filter(Boolean).join(", ");

export const accountCsv = (rows: ReportRow[]) =>
  toCsv(
    ["Name", "Sign-in name", "Type", "State", "Created", "Last sign-in", "Password set", "Expires"],
    rows.map((r) => [
      r.name,
      r.sam,
      r.kind,
      r.kind === "group" ? "" : state(r),
      r.createdAt ?? "",
      r.lastLogonAt ?? "",
      r.passwordLastSetAt ?? "",
      r.accountExpiresAt ?? "",
    ]),
  );

export const lockoutCsv = (rows: Lockout[], controller: string) =>
  toCsv(
    ["Time", "Account", "Caller computer", "State now", "Read from"],
    rows.map((l) => [l.at ?? "", l.sam, l.caller, l.account ? state(l.account) : "", controller]),
  );
