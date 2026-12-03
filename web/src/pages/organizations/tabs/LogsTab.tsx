import { useApi } from "../../../api/hooks";
import type { LogSettings } from "../../../api/types";
import { Card, ErrorState, KeyValueList, Spinner } from "../../../components/ui";
import { formatSize } from "../../../lib/format";
import { SyslogDestinationsTab } from "../../settings/SyslogDestinationsTab";
import type { LevelTabProps } from "../levelTabs";

/**
 * The "Logs" tab of an organization (ADR-0060): how its device logs are kept (set by the platform's administrators)
 * and the syslog destinations it keeps of its own. A destination on a private address waits for a super administrator.
 */
export function LogsTab({ id }: LevelTabProps) {
  const s = useApi<LogSettings>(`/organizations/${id}/log-settings`);
  return (
    <div className="flex flex-col gap-5">
      <Card title="How logs are kept">
        {s.isPending ? (
          <Spinner />
        ) : s.isError ? (
          <ErrorState error={s.error} onRetry={() => void s.refetch()} />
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
