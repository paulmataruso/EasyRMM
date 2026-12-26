import { Link, useSearchParams } from "react-router";
import { useWinmodRead } from "../../winmod";
import { summary } from "./settings";
import type { UserPolicy } from "./types";

/** The password policy that counts for one user, in a line, with a way to the policies. */
export function UserPolicyLine({ deviceId, userId, onShow }: { deviceId: string; userId: string; onShow: () => void }) {
  const read = useWinmodRead<UserPolicy>(deviceId, "active_directory.lockout_policy_user", { id: userId });
  const p = read.data?.data ?? null;
  // The same view, with the password policies as its section: Back returns to the users.
  const [params] = useSearchParams();
  const policies = new URLSearchParams(params);
  policies.set("section", "password-policies");
  const problem = read.error ? "could not be read" : (read.data?.failure?.message ?? (read.data && !p ? read.data.lost : null));
  return (
    <p className="text-xs text-muted">
      Password policy: {p ? `${p.source === "default" ? "Domain policy" : p.name} (${summary(p)}).` : (problem ?? "reading…")}{" "}
      <Link to={{ search: `?${policies.toString()}` }} className="text-accent underline" onClick={onShow}>
        Show policies
      </Link>
    </p>
  );
}
