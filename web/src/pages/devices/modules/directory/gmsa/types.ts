// What active_directory.gmsa_list answers (ADR-0135). It never carries a password.

export interface KdsKey {
  state: "none" | "waiting" | "ready" | "unknown";
  effectiveAt: string | null;
  usableAt: string | null;
}

export interface GmsaPrincipal {
  /** Empty when the directory could not resolve it. */
  id: string;
  name: string;
  kind: string;
}

export interface Gmsa {
  id: string;
  name: string;
  dnsName: string;
  enabled: boolean;
  container: string;
  createdAt: string | null;
  intervalDays: number | null;
  spns: string[];
  allowed: GmsaPrincipal[];
  protection: "none" | "protected";
  reason: string;
}

export interface GmsaList {
  key: KdsKey;
  items: Gmsa[];
  more: boolean;
}
