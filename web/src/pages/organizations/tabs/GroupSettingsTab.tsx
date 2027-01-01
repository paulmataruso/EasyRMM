import { useState } from "react";
import { api, fieldError } from "../../../api/client";
import { useApi, useApiMutation } from "../../../api/hooks";
import type { DeviceGroupDetail } from "../../../api/types";
import { useToast } from "../../../components/Toast";
import { Alert, Button, Card, ErrorState, InlineError, SelectField, Spinner } from "../../../components/ui";
import { formatDateTime } from "../../../lib/format";
import { DEFAULT_VERBOSE_HOURS, VERBOSE_HOURS } from "../../devices/agentLogsText";
import type { LevelTabProps } from "../levelTabs";

/** The Settings tab of a device group. */
export function GroupSettingsTab({ id }: LevelTabProps) {
  const group = useApi<DeviceGroupDetail>(`/device-groups/${id}`);
  if (group.isPending) return <Spinner />;
  if (group.isError) return <ErrorState error={group.error} onRetry={() => void group.refetch()} />;
  return <VerboseLogging group={group.data} />;
}

/** Group-wide verbose agent logging: every device in the group logs at Debug for a while, including ones added meanwhile. */
function VerboseLogging({ group: g }: { group: DeviceGroupDetail }) {
  const toast = useToast();
  const [hours, setHours] = useState(DEFAULT_VERBOSE_HOURS);
  const on = g.verboseUntil !== null && new Date(g.verboseUntil).getTime() > Date.now();
  const start = useApiMutation(
    () =>
      api.put<{ until: string }>(`/device-groups/${g.id}/agent-logs/verbose`, {
        hours,
      }),
    {
      invalidate: [`/device-groups/${g.id}`, "/audit"],
      onSuccess: (r) => toast.success(`Verbose logging is on until ${formatDateTime(r.until)}.`),
    },
  );
  const stop = useApiMutation(() => api.del(`/device-groups/${g.id}/agent-logs/verbose`), {
    invalidate: [`/device-groups/${g.id}`, "/audit"],
    onSuccess: () => toast.success("Verbose logging turned off."),
  });
  return (
    <Card title="Verbose agent logging">
      <div className="flex max-w-xl flex-col gap-3.5">
        <p className="text-sm text-muted">
          The EasyRMM agent on every device in this group logs at Debug for a while, which shows more of what it does. It covers devices
          added meanwhile, returns to Info by itself, and turning it on is recorded in the audit log.
        </p>
        {on ? (
          <Alert tone="info" title="Verbose logging is on">
            <span className="flex flex-wrap items-center gap-x-3 gap-y-1">
              <span>Until {formatDateTime(g.verboseUntil!)}.</span>
              <Button size="sm" onClick={() => stop.mutate(undefined)} loading={stop.isPending}>
                Turn off
              </Button>
            </span>
          </Alert>
        ) : (
          <>
            <SelectField
              label="For"
              value={String(hours)}
              onChange={(e) => setHours(Number(e.target.value))}
              error={fieldError(start.error, "hours")}
            >
              {VERBOSE_HOURS.map((h) => (
                <option key={h} value={h}>
                  {h === 1 ? "1 hour" : `${h} hours`}
                  {h === DEFAULT_VERBOSE_HOURS ? " (default)" : ""}
                </option>
              ))}
            </SelectField>
            <div>
              <Button variant="primary" onClick={() => start.mutate(undefined)} loading={start.isPending}>
                Turn on
              </Button>
            </div>
          </>
        )}
        <InlineError error={start.error ?? stop.error} fields={["hours"]} />
      </div>
    </Card>
  );
}
