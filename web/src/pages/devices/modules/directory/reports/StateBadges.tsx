import { Lock } from "lucide-react";
import { Badge } from "../../../../../components/ui";
import type { UserRow } from "../types";

/** A user's or computer's state, in the words of the Users card. */
export function StateBadges({ u }: { u: UserRow }) {
  return (
    <span className="inline-flex flex-wrap gap-1">
      <Badge tone={u.enabled ? "ok" : "neutral"}>{u.enabled ? "Enabled" : "Disabled"}</Badge>
      {u.lockedOut && <Badge tone="danger">Locked out</Badge>}
      {u.passwordExpired && <Badge tone="warn">Password expired</Badge>}
      <ProtectionBadge u={u} />
    </span>
  );
}

export function ProtectionBadge({ u }: { u: Pick<UserRow, "protection" | "reason"> }) {
  if (u.protection === "protected")
    return (
      <Badge tone="info" icon={<Lock className="size-3" aria-hidden />} title={`Protected: ${u.reason}. EasyRMM never changes it.`}>
        Protected
      </Badge>
    );
  if (u.protection === "service")
    return (
      <Badge tone="warn" title={`Looks like a service account: ${u.reason}`}>
        Service account
      </Badge>
    );
  return null;
}
