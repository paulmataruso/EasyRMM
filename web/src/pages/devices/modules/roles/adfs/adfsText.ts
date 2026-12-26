import type { AdfsCertificate, AdfsRelyingParty } from "./types";

/** A certificate with fewer days than this left is shown in amber; an expired one in red. */
export const WARN_DAYS = 30;

const DAY_MS = 86_400_000;

export type ExpiryTone = "danger" | "warn" | "ok" | "neutral";

export function expiry(expires: string | null, now = Date.now()): { tone: ExpiryTone; text: string } {
  if (!expires) return { tone: "neutral", text: "Unknown" };
  const left = new Date(expires).getTime() - now;
  if (left <= 0) return { tone: "danger", text: "Expired" };
  const days = Math.floor(left / DAY_MS);
  return { tone: days < WARN_DAYS ? "warn" : "ok", text: days === 1 ? "1 day left" : `${days} days left` };
}

const USES: Record<AdfsCertificate["use"], string> = {
  ssl: "TLS (HTTPS)",
  service_communications: "Service communications",
  token_signing: "Token signing",
  token_decrypting: "Token decrypting",
};

export function usedFor(c: AdfsCertificate): string {
  if (c.use !== "token_signing" && c.use !== "token_decrypting") return USES[c.use];
  return `${USES[c.use]} (${c.primary ? "primary" : "secondary"})`;
}

/** The certificates, the one that runs out first at the top; one with no date (not found) above all. */
export function byExpiry(certs: AdfsCertificate[]): AdfsCertificate[] {
  const at = (c: AdfsCertificate) => (c.expires ? new Date(c.expires).getTime() : 0);
  return [...certs].sort((a, b) => at(a) - at(b));
}

/**
 * The certificates that need a person: expired, or running out within the warning days. A secondary token certificate
 * is the old one left behind after a rollover (or the next one), so its end harms nothing and is not counted.
 */
export function attention(certs: AdfsCertificate[], now = Date.now()) {
  const live = certs.filter((c) => c.primary).map((c) => expiry(c.expires, now).tone);
  return { expired: live.filter((t) => t === "danger").length, soon: live.filter((t) => t === "warn").length };
}

/** What is wrong with a relying party trust, the worst first. */
export function trustHealth(t: AdfsRelyingParty, now = Date.now()): { tone: ExpiryTone; text: string } {
  if (!t.enabled) return { tone: "neutral", text: "Disabled" };
  const certs = [t.encryptionExpires, t.signingExpires].filter((e) => e !== null).map((e) => expiry(e, now).tone);
  if (certs.includes("danger")) return { tone: "danger", text: "Certificate expired" };
  if (t.checkSucceeded === false) return { tone: "danger", text: "Metadata check failed" };
  if (t.conflict) return { tone: "warn", text: "Differs from partner's metadata" };
  if (certs.includes("warn")) return { tone: "warn", text: "Certificate expires soon" };
  if (!t.monitoring) return { tone: "neutral", text: "Not monitored" };
  if (t.lastChecked === null) return { tone: "neutral", text: "Not checked yet" };
  return { tone: "ok", text: "OK" };
}

/** The farm behavior level with the Windows Server release it stands for. */
export function behaviorText(level: number): string {
  const release: Record<number, string> = { 1: "Windows Server 2012 R2", 3: "Windows Server 2016", 4: "Windows Server 2019 or later" };
  return release[level] ? `${level} (${release[level]})` : String(level);
}
