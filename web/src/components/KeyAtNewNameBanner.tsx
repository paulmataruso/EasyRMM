import { Link } from "react-router";
import { useAuth } from "../auth/AuthContext";

/**
 * After a move to a new console name (ADR-0061): a person whose security keys were all made for an earlier name is
 * asked to add one at this name. Their old keys still work through the old name's list of origins, but that list goes
 * away with the old name.
 */
export function KeyAtNewNameBanner() {
  const user = useAuth().session?.user;
  const all = user?.keysFromOldName ?? 0;
  if (!user || all === 0 || all < user.securityKeys) return null;
  return (
    <div className="px-4 pt-3 sm:px-6 lg:px-8" data-testid="key-at-new-name-banner">
      <div role="status" className="rounded-lg border border-info/40 bg-info-soft px-3 py-2 text-sm text-fg">
        Your {all === 1 ? "security key was" : "security keys were"} made for this console's old name. They still work.{" "}
        <Link to="/account" className="underline">
          Add a key at this name
        </Link>{" "}
        so you can still sign in when the old name is gone.
      </div>
    </div>
  );
}
