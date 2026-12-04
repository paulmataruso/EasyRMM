import type { BackupEvent, BackupEvents as BackupEventsData } from "../../../api/types";
import { Badge, Card, type Tone } from "../../../components/ui";
import { formatDateTime, formatRelative } from "../../../lib/format";
import { hresult, useBackupRead } from "./winmod";

// The backup events of the last week (ADR-0077 section 6): Windows Server Backup's own log and File History's. Only the
// time, what happened and the error code are kept: an event's text holds paths and user names.

/** What an event says, in words; the ids are those of ADR-0077 (to confirm on a real run). */
export function eventText(e: BackupEvent): { label: string; tone: Tone } {
  if (e.product === "file_history") return { label: e.level <= 1 ? "File History: serious error" : "File History: error", tone: "danger" };
  switch (e.id) {
    case 4:
      return { label: "Backup succeeded", tone: "ok" };
    case 5:
    case 19:
      return { label: "Backup failed", tone: "danger" };
    case 49:
      return { label: "Backup target not found", tone: "warn" };
    default:
      return { label: `Backup event ${e.id}`, tone: "neutral" };
  }
}

export function BackupEventsPanel({ deviceId }: { deviceId: string }) {
  const read = useBackupRead<BackupEventsData>(deviceId, "events", {}, true, 60);
  const data = read.data?.ok ? (read.data.data ?? null) : null;
  const events = data?.events ?? [];
  return (
    <Card title="Events">
      {!data ? (
        <p className="text-sm text-muted">{read.data && !read.data.ok ? "The events could not be read." : "Reading the backup events."}</p>
      ) : (
        <>
          {!data.wsbAvailable && !data.fileHistoryAvailable && (
            <p className="text-sm text-muted">This computer's backup logs are off, so no events are kept.</p>
          )}
          {events.length === 0 && (data.wsbAvailable || data.fileHistoryAvailable) && (
            <p className="text-sm text-muted">No backup events in the last {data.windowDays} days.</p>
          )}
          {events.length > 0 && (
            <ul className="flex flex-col gap-1.5 text-sm">
              {events.map((e, i) => {
                const t = eventText(e);
                return (
                  <li key={`${e.at}-${e.id}-${i}`} className="flex flex-wrap items-center gap-2">
                    <Badge tone={t.tone}>{t.label}</Badge>
                    <span title={formatDateTime(e.at)}>{formatRelative(e.at)}</span>
                    {e.hresult !== null && <span className="font-mono text-xs text-muted">{hresult(e.hresult)}</span>}
                  </li>
                );
              })}
            </ul>
          )}
          <p className="mt-3 text-xs text-muted">
            The last {data.windowDays} days, read about every hour. Only the time and the error code are kept, never the text of an event.
          </p>
        </>
      )}
    </Card>
  );
}
