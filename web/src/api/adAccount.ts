// The Active Directory account of an organization or a site (ADR-0125). The password goes to the server when it is set
// and never comes back; the screens that act with the account are told only which one applies.

import { useApi } from "./hooks";

export interface AdAccount {
  id: string;
  /** Empty for someone who may not read credentials. */
  username: string;
  setAt: string | null;
  setBy: string;
  canReveal: boolean;
}

export interface AdAccountCardData {
  level: "organization" | "site";
  own: AdAccount | null;
  /** The organization's, at a site without its own. */
  inherited: AdAccount | null;
  canManage: boolean;
  canTest: boolean;
}

export interface AdAccountUse {
  applies: boolean;
  username: string;
  level: "" | "organization" | "site";
  /** The keystore is open, so the account can be read now. */
  ready: boolean;
}

/** Which account applies to a computer. Someone without the right to know gets an error, which the screens treat as none. */
export function useAdAccountFor(deviceId: string | null) {
  return useApi<AdAccountUse>(deviceId ? `/devices/${deviceId}/ad-account` : null, undefined, { staleTime: 15_000 });
}

/** "CORP\svc (the site's)" */
export function adAccountName(a: AdAccountUse): string {
  return `${a.username} (${a.level === "site" ? "the site's" : "the organization's"})`;
}

export const SEALED_AD_TEXT = "The keystore is sealed. Open it under Settings, Keystore.";
