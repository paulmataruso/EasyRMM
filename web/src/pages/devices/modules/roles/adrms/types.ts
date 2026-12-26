/** adrms.status's data (ADR-0140). Only `configured` is filled in on a server with no cluster set up. */
export interface AdRmsStatus {
  configured: boolean;
  intranetLicensingUrl: string;
  intranetCertificationUrl: string;
  extranetLicensingUrl: string;
  extranetCertificationUrl: string;
  /** Whether the service connection point is registered in Active Directory; null when unknown. */
  scpRegistered: boolean | null;
  servers: string[] | null;
  database: { kind: "wid" | "sql" | ""; server: string };
  certificate: { name: string; expiresAt: string | null };
  appPool: { name: string; state: string };
  services: { name: string; displayName: string; state: string; startType: string }[] | null;
  events: { time: string; id: number; level: "warning" | "error"; message: string }[] | null;
  notes: string[] | null;
}
