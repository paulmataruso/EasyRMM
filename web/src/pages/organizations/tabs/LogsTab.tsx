import { Link } from "react-router";
import { useApi } from "../../../api/hooks";
import type { LogSettings } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { Card, ErrorState, KeyValueList, Spinner } from "../../../components/ui";
import { formatSize } from "../../../lib/format";
import { LogValuesForm } from "../../settings/LogValuesForm";
import { SyslogDestinationsTab } from "../../settings/SyslogDestinationsTab";
import type { LevelTabProps } from "../levelTabs";

/**
 * The "Logs" tab of an organization (ADR-0060, ADR-0143): how its device logs are kept and the syslog destinations it
 * keeps of its own. Retention, mode and limits are the platform's administrators' to set, for any organization
 * (`settings.manage`); everyone else reads what is in effect. A destination on a private address waits for a super
 * administrator.
 */
export function LogsTab({ id }: LevelTabProps) {
  const { canGlobal } = useAuth();
  const edits = canGlobal("settings.manage");
  const path = `/organizations/${id}/log-settings`;
  const s = useApi<LogSettings>(path);
  return (
    <div className="flex flex-col gap-5">
      <Card title="How logs are kept">
        {s.isPending ? (
          <Spinner />
        ) : s.isError ? (
          <ErrorState error={s.error} onRetry={() => void s.refetch()} />
        ) : edits ? (
          <>
            <p className="mb-3 text-sm text-muted">
              For this organization. A value left on Inherit or blank follows the platform&apos;s, set in{" "}
              <Link to="/settings?tab=log-settings" className="text-accent hover:underline">
                Settings, Log settings
              </Link>
              .
            </p>
            <LogValuesForm path={path} settings={s.data} inherits />
          </>
        ) : (
          <>
            <KeyValueList
              narrow
              items={[
                ["Mode", s.data.effective.mode === "forward" ? "Forward only: logs are not kept here" : "Kept, and sent to destinations"],
                ["Kept for", s.data.effective.mode === "forward" ? "Not kept (held at most 7 days until forwarded)" : `${s.data.effective.retentionDays} days`],
                ["Most per device a day", formatSize(s.data.effective.deviceDailyBytes)],
                ["Most for the organization a day", s.data.effective.organizationDailyBytes > 0 ? formatSize(s.data.effective.organizationDailyBytes) : "No limit"],
              ]}
            />
            <p className="mt-3 text-sm text-muted">Your MSP sets these. Ask them to change how long this organization&apos;s logs are kept.</p>
          </>
        )}
      </Card>
      <SyslogDestinationsTab owner={{ kind: "organization", id }} />
    </div>
  );
}
