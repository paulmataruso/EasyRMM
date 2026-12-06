// What the keystore can do for one organization's keys now (the server's GET /organizations/{id}/keystore-readiness).
// Sealing a key needs the organization's key, not an open keystore; reading one back needs it open.

import { useApi } from "../../api/hooks";

export type KeystoreReadinessState = "ready" | "sealed" | "recovery_pending" | "not_set_up" | "unreachable" | "setup_at_host";

export interface KeystoreReadiness {
  state: KeystoreReadinessState;
  /** The organization already has its credential key. */
  orgCredentialKey: boolean;
  /** A new secret can be sealed now. */
  canSeal: boolean;
  /** A stored secret can be read now (a restore, a reveal). */
  canOpen: boolean;
}

export function useKeystoreReadiness(organizationId: string | null | undefined) {
  return useApi<KeystoreReadiness>(organizationId ? `/organizations/${organizationId}/keystore-readiness` : null, undefined, { staleTime: 15_000 });
}
