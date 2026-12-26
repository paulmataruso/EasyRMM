import { useWinmodRead } from "../../winmod";
import { summary } from "./settings";
import type { UserPolicy } from "./types";

/** The password policy that counts for one user, in a line, with a way to the policies. */
export function UserPolicyLine({ deviceId, userId, onShow }: { deviceId: string; userId: string; onShow: () => void }) {
  const read = useWinmodRead<UserPolicy>(deviceId, "active_directory.lockout_policy_user", { id: userId });
  const p = read.data?.data ?? null;
  const problem = read.error ? "could not be read" : (read.data?.failure?.message ?? (read.data && !p ? read.data.lost : null));
  return (
    <p className="text-xs text-muted">
      Password policy: {p ? `${p.source === "default" ? "Domain policy" : p.name} (${summary(p)}).` : (problem ?? "reading…")}{" "}
      <a
        href="#password-policies"
        className="text-accent underline"
        onClick={() => {
          onShow();
          document.getElementById("password-policies")?.scrollIntoView();
        }}
      >
        Show policies
      </a>
    </p>
  );
}
