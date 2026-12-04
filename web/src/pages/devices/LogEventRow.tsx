import { useState, type ReactNode } from "react";
import type { CollectedLogEvent } from "../../api/types";
import { Badge, type Tone } from "../../components/ui";
import { collectedChannel, collectedSourceName, eventSummary } from "./collectedLogsText";

const LEVEL_TONE: Record<CollectedLogEvent["level"], Tone> = { debug: "neutral", info: "info", warn: "warn", error: "danger" };

/**
 * One collected event (ADR-0060, Searching and viewing), on a device's Collected logs and on the Logs page: its time,
 * level, source and code, a summary line (a template for the event IDs the console knows, else the event's message),
 * and every field when it opens. Text from computers is shown as text, never as HTML or Markdown. An event that records
 * a change EasyRMM made says so: it opened no alert.
 */
export function LogEventRow({ event: e, where, onOpenOnComputer }: {
  event: CollectedLogEvent;
  /** Where the event came from, for a list of many devices. */
  where?: ReactNode;
  /** Open an event on the computer itself (ADR-0068, With ADR-0060). */
  onOpenOnComputer?: (e: { log: string; record: number; time: string }) => void;
}) {
  const [open, setOpen] = useState(false);
  const log = collectedChannel(e.source);
  const record = Number(e.fields?.record);
  const fields = Object.entries(e.fields ?? {});
  const sensitive = Object.entries(e.sensitive ?? {});
  const details = fields.length + sensitive.length > 0;
  const summary = eventSummary(e);
  return (
    <li className="px-3 py-2 text-sm">
      <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1">
        <time className="font-mono text-xs text-subtle" dateTime={e.time}>
          {new Date(e.time).toLocaleString()}
        </time>
        <Badge tone={LEVEL_TONE[e.level]}>{e.level}</Badge>
        {where}
        <span className="text-xs text-subtle">{collectedSourceName(e.source)}</span>
        {e.id && <span className="font-mono text-xs text-subtle">{e.id}</span>}
        <span className="min-w-0 flex-1 break-words text-fg">{summary}</span>
        {e.cause && (
          <Badge tone="accent" title="EasyRMM made this change itself, so it opened no alert">
            Made by EasyRMM: {e.cause}
          </Badge>
        )}
        {details && (
          <button type="button" className="text-xs text-accent hover:underline" aria-expanded={open} onClick={() => setOpen((v) => !v)}>
            {open ? "Hide details" : "Details"}
          </button>
        )}
        {onOpenOnComputer && log && Number.isInteger(record) && record > 0 && (
          <button type="button" className="text-xs text-accent hover:underline" onClick={() => onOpenOnComputer({ log, record, time: e.time })}>
            Open on the computer
          </button>
        )}
      </div>
      {open && (
        <dl className="mt-2 grid grid-cols-[max-content_1fr] gap-x-4 gap-y-1 rounded-md bg-surface-2 p-2 font-mono text-xs">
          {summary !== e.message && (
            <div className="contents">
              <dt className="text-subtle">message</dt>
              <dd className="break-all">{e.message}</dd>
            </div>
          )}
          {fields.map(([k, v]) => (
            <div key={k} className="contents">
              <dt className="text-subtle">{k}</dt>
              <dd className="break-all">{v}</dd>
            </div>
          ))}
          {sensitive.map(([k, v]) => (
            <div key={k} className="contents">
              <dt className="text-subtle">{k}</dt>
              <dd className="break-all">{v}</dd>
            </div>
          ))}
        </dl>
      )}
    </li>
  );
}
