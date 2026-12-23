// The monthly device counts' filters (ADR-0122), for the report and its schedule.

export const BREAKDOWNS: [string, string][] = [
  ["", "Organizations"],
  ["site", "Sites"],
];

/** The calendar month (UTC) before now, or now's with back 0, as 2026-11. */
export function utcMonth(back: number, now = new Date()): string {
  return new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - back, 1)).toISOString().slice(0, 7);
}
