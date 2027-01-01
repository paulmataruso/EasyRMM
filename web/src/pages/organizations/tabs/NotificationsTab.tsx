import { Link } from "react-router";
import { useAuth } from "../../../auth/AuthContext";
import { ChannelsPanel } from "../../notifications/ChannelsPanel";
import { RulesPanel } from "../../notifications/RulesPanel";
import type { LevelTabProps } from "../levelTabs";

/**
 * The "Notifications" tab of an organization (ADR-0053, ADR-0072): its own channels, the platform channels shared with
 * it (name and kind only), what it is told about them, and the delivery log. `notification.manage` shows it.
 */
export function NotificationsTab({ level, id }: LevelTabProps) {
  const { canAt } = useAuth();
  if (level !== "organization") return null;
  return (
    <div className="flex flex-col gap-4">
      <ChannelsPanel organizationId={id} />
      <RulesPanel organizationId={id} />
      {canAt("monitoring.view", { organizationId: id }) && (
        <p className="text-sm text-muted">
          Maintenance windows, which hold these notifications while a site is worked on, are on the{" "}
          <Link to="?tab=maintenance-windows" className="text-accent hover:underline">
            Maintenance windows tab
          </Link>
          .
        </p>
      )}
    </div>
  );
}
