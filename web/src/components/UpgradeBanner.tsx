import { Link } from "react-router";
import { useAuth } from "../auth/AuthContext";
import { stepLabel, upgrading, useUpdaterStatus } from "../pages/settings/updaterStatus";
import { Spinner } from "./ui";

/**
 * A slim bar across the console, for super administrators, while the host updater upgrades or rolls back this
 * deployment, or holds the server (ADR-0052). The status is polled every 30 seconds, and every 5 while it shows.
 */
export function UpgradeBanner() {
  const { isSuperAdmin } = useAuth();
  const q = useUpdaterStatus(isSuperAdmin);
  const s = q.data;
  if (!isSuperAdmin || !upgrading(s) || !s) return null;
  const a = s.attempt?.result === "running" ? s.attempt : undefined;
  const what = a?.action === "rollback" ? "rolled back" : "upgraded";
  const detail = [a ? stepLabel(a.step) : null, a?.to ? `to ${a.to}` : null].filter(Boolean).join(" ");
  return (
    <div className="px-4 pt-3 sm:px-6 lg:px-8" data-testid="upgrade-banner">
      <div role="status" className="flex items-center gap-2 rounded-lg border border-info/40 bg-info-soft px-3 py-2 text-sm text-fg">
        <Spinner />
        <span>
          EasyRMM is being {what}…{detail && <> {detail}.</>}{" "}
          <Link to="/settings?tab=deployment" className="underline">
            Deployment
          </Link>
        </span>
      </div>
    </div>
  );
}
