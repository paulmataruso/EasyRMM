import type { AdRmsStatus } from "./types";

/** A certificate this close to its end is warned about. */
export const CERT_WARN_DAYS = 60;

/** Whole days until `iso`, negative once it has passed. */
export const daysUntil = (iso: string, now: Date) => Math.floor((new Date(iso).getTime() - now.getTime()) / 86_400_000);

/** What is wrong with a set-up cluster: an ended certificate, a stopped application pool or a stopped automatic service. */
export function problems(st: AdRmsStatus, now: Date): string[] {
  const found: string[] = [];
  const end = st.certificate.expiresAt;
  if (end && daysUntil(end, now) < 0) found.push("The server licensor certificate has ended.");
  if (st.appPool.state !== "Started") {
    found.push(st.appPool.state ? `The application pool ${st.appPool.name} is ${st.appPool.state.toLowerCase()}.` : `The application pool ${st.appPool.name} is missing.`);
  }
  for (const s of st.services ?? []) {
    if (s.startType === "Automatic" && s.state !== "Running") found.push(`The service ${s.displayName} is ${s.state.toLowerCase()}.`);
  }
  return found;
}
