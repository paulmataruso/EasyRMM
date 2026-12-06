// The keystore's state, in words, on the pages that seal and show secrets (today the credentials panel; the SSH and CA
// backup pages follow).
// It says nothing while the keystore is ready. Sealing a key needs the organization's key but not an open keystore, so a
// sealed keystore is a note, not a block.

import { Link } from "react-router";
import { useAuth } from "../../auth/AuthContext";
import { Alert } from "../ui";
import { useKeystoreReadiness, type KeystoreReadiness } from "./useKeystoreReadiness";

/** The notice's words for a readiness answer; null when the keystore is ready. */
export function keystoreNoticeText(r: KeystoreReadiness): { tone: "info" | "warn"; text: string; link: boolean } | null {
  switch (r.state) {
    case "ready":
      return null;
    case "not_set_up":
      return { tone: "warn", text: "Secrets cannot be stored yet: the keystore is not set up.", link: true };
    case "setup_at_host":
      return { tone: "warn", text: "Secrets cannot be stored yet: the keystore is not set up. It is set up at the server itself; the keystore guide says how.", link: false };
    case "unreachable":
      return { tone: "warn", text: "The keystore cannot be reached.", link: false };
    case "recovery_pending":
      return {
        tone: r.orgCredentialKey ? "info" : "warn",
        text: r.orgCredentialKey
          ? "New secrets can still be saved; showing one needs the keystore's recovery check finished."
          : "The keystore's recovery check must be finished once to make this organization's key.",
        link: true,
      };
    case "sealed":
      return r.orgCredentialKey
        ? { tone: "info", text: "New secrets can still be saved; showing one needs the keystore open.", link: true }
        : { tone: "warn", text: "The keystore must be open once to make this organization's key.", link: true };
  }
}

export function KeystoreNotice({ organizationId, className }: { organizationId: string | null | undefined; className?: string }) {
  const { can } = useAuth();
  const readiness = useKeystoreReadiness(organizationId);
  if (!readiness.data) return null;
  const notice = keystoreNoticeText(readiness.data);
  if (!notice) return null;
  return (
    <Alert tone={notice.tone} className={className}>
      {notice.text}
      {notice.link && can("settings.manage") && (
        <>
          {" "}
          <Link to="/settings?tab=keystore" className="text-accent hover:underline">
            Open the keystore page
          </Link>
        </>
      )}
    </Alert>
  );
}
