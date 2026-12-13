import type { ReactNode } from "react";
import { useApi } from "../../../api/hooks";
import type { NtpDeviceTime } from "../../../api/ntp";
import { Alert, Badge, Card, KeyValueList } from "../../../components/ui";
import { formatDateTime, formatRelative } from "../../../lib/format";
import { SCOPE_NAME, skewText, STATUS, verdictText } from "../../time/timeText";

/** The policy that covers a computer and how the computer stands against it (ADR-0086, amendment 1), above the tab's own cards. */
export function useDeviceTime(deviceId: string, watch = false) {
  return useApi<NtpDeviceTime>(`/devices/${deviceId}/time`, undefined, { refetchInterval: watch ? 3_000 : 30_000 });
}

export function TimePolicyCard({ time }: { time: NtpDeviceTime | undefined }) {
  if (!time) return null;
  const skew = skewText(time);
  const s = STATUS[time.verdict.status];
  return (
    <>
      {skew && (
        <Alert tone="danger" title="The server refuses this computer's requests">
          {skew}. The agent cannot check in until the clock is right. Check the time zone first, then the time source.
        </Alert>
      )}
      <Card title="Time policy">
        {time.policy === "" ? (
          <p className="text-sm text-muted">No time policy covers this computer. Set one for its organization, site or group on their Time tab.</p>
        ) : (
          <KeyValueList
            items={[
              ["Set at", SCOPE_NAME[time.policy]],
              ["Time servers", time.policyServers || "Not managed"],
              ["Time zone", time.policyTimezone || "Not managed"],
              [
                "This computer",
                <span key="s" className="inline-flex items-center gap-2">
                  <Badge tone={s.tone}>{s.label}</Badge>
                  <span className="text-muted">{verdictText(time.verdict, time.attempts)}</span>
                </span>,
              ],
              ...(time.lastApplyAt ? [["Last set by the server", <span key="a" title={formatDateTime(time.lastApplyAt)}>{formatRelative(time.lastApplyAt)}</span>] as [string, ReactNode]] : []),
              ...(time.note ? [["Last refusal", time.note] as [string, string]] : []),
            ]}
          />
        )}
      </Card>
    </>
  );
}
