import { useMemo, useState } from "react";
import { ChevronLeft, ChevronRight } from "lucide-react";
import { useApi, useOrganizations, useSites } from "../../api/hooks";
import type {
  ScheduleCalendar as Calendar,
  ScheduleCalendarEntry,
  ScheduleCalendarWindow,
} from "../../api/types";
import {
  Badge,
  Button,
  ErrorState,
  Select,
  Spinner,
  Toolbar,
  type Tone,
} from "../../components/ui";
import { plural } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { RunReportDialog } from "./RunReport";

/** The tone of a chip: a run's outcome, or for one still to come, whether it will start. */
export function entryTone(
  e: Pick<
    ScheduleCalendarEntry,
    "kind" | "state" | "outcome" | "outsideWindow" | "waiting"
  >,
): Tone {
  if (e.kind === "upcoming")
    return e.outsideWindow || e.waiting ? "warn" : "info";
  if (e.outcome === "failed" || e.state === "failed") return "danger";
  if (e.outcome === "partial") return "warn";
  if (e.state === "succeeded") return "ok";
  return "neutral";
}

/** Why a coming run will not start, in words; empty when it will. */
export function entryNote(
  e: Pick<
    ScheduleCalendarEntry,
    "kind" | "outsideWindow" | "waiting" | "windowName"
  >,
): string {
  if (e.kind !== "upcoming") return "";
  if (e.waiting)
    return "Waiting for approval: it will be skipped until a second person approves it.";
  if (e.outsideWindow)
    return `Outside the maintenance window "${e.windowName}": it will be skipped.`;
  return "";
}

const hm = (iso: string) =>
  new Date(iso).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
const dayKey = (d: Date) => `${d.getFullYear()}-${d.getMonth()}-${d.getDate()}`;

/** The weeks of a month as rows of seven days, Monday first, with the days of the neighbouring months that fill them. */
export function monthGrid(year: number, month: number): Date[][] {
  const first = new Date(year, month, 1);
  const start = new Date(year, month, 1 - ((first.getDay() + 6) % 7));
  const weeks: Date[][] = [];
  for (let w = 0; w < 6; w++) {
    const row = Array.from(
      { length: 7 },
      (_, i) =>
        new Date(
          start.getFullYear(),
          start.getMonth(),
          start.getDate() + w * 7 + i,
        ),
    );
    if (w >= 4 && row[0]!.getMonth() !== month) break;
    weeks.push(row);
  }
  return weeks;
}

/** The runs, past and coming, of the scheduled tasks by day, with the maintenance windows that allow tasks. */
export function ScheduleCalendar() {
  const [cursor, setCursor] = useState(() => {
    const n = new Date();
    return { year: n.getFullYear(), month: n.getMonth() };
  });
  // The tree and these two choices say the same thing: both are the address (ADR-0143).
  const url = useUrlState();
  const organizationId = url.get("organizationId");
  const siteId = url.get("siteId");
  const [report, setReport] = useState<ScheduleCalendarEntry | null>(null);
  const orgs = useOrganizations();
  const sites = useSites(organizationId || null);
  const weeks = useMemo(() => monthGrid(cursor.year, cursor.month), [cursor]);
  const from = weeks[0]![0]!;
  const to = new Date(
    weeks[weeks.length - 1]![6]!.getFullYear(),
    weeks[weeks.length - 1]![6]!.getMonth(),
    weeks[weeks.length - 1]![6]!.getDate() + 1,
  );
  const cal = useApi<Calendar>(
    "/scheduled-tasks/calendar",
    {
      from: from.toISOString(),
      to: to.toISOString(),
      organizationId: organizationId || undefined,
      siteId: siteId || undefined,
    },
    { keepPrevious: true },
  );

  const byDay = useMemo(() => {
    const m = new Map<
      string,
      { entries: ScheduleCalendarEntry[]; windows: ScheduleCalendarWindow[] }
    >();
    const slot = (k: string) =>
      m.get(k) ?? m.set(k, { entries: [], windows: [] }).get(k)!;
    for (const e of cal.data?.entries ?? [])
      slot(dayKey(new Date(e.at))).entries.push(e);
    for (const w of cal.data?.windows ?? [])
      slot(dayKey(new Date(w.start))).windows.push(w);
    return m;
  }, [cal.data]);

  const step = (by: number) =>
    setCursor((c) => ({
      year: new Date(c.year, c.month + by, 1).getFullYear(),
      month: new Date(c.year, c.month + by, 1).getMonth(),
    }));
  const title = new Date(cursor.year, cursor.month, 1).toLocaleDateString([], {
    month: "long",
    year: "numeric",
  });
  const today = dayKey(new Date());

  return (
    <div>
      <Toolbar>
        <Button
          variant="ghost"
          aria-label="Previous month"
          onClick={() => step(-1)}
        >
          <ChevronLeft className="size-4" aria-hidden />
        </Button>
        <div
          className="min-w-36 text-center text-sm font-medium text-fg"
          aria-live="polite"
        >
          {title}
        </div>
        <Button variant="ghost" aria-label="Next month" onClick={() => step(1)}>
          <ChevronRight className="size-4" aria-hidden />
        </Button>
        <Button
          variant="ghost"
          onClick={() =>
            setCursor({
              year: new Date().getFullYear(),
              month: new Date().getMonth(),
            })
          }
        >
          Today
        </Button>
        <Select
          aria-label="Organization"
          value={organizationId}
          onChange={(e) => url.set({ organizationId: e.target.value, siteId: null, groupId: null, deviceId: null })}
          className="max-w-[14rem]"
        >
          <option value="">Every organization</option>
          {orgs.items.map((o) => (
            <option key={o.id} value={o.id}>
              {o.name}
            </option>
          ))}
        </Select>
        {organizationId && (
          <Select
            aria-label="Site"
            value={siteId}
            onChange={(e) => url.set({ siteId: e.target.value, groupId: null, deviceId: null })}
            className="max-w-[14rem]"
          >
            <option value="">Every site</option>
            {sites.items.map((s) => (
              <option key={s.id} value={s.id}>
                {s.name}
              </option>
            ))}
          </Select>
        )}
      </Toolbar>

      {cal.isPending ? (
        <Spinner />
      ) : cal.isError ? (
        <ErrorState error={cal.error} onRetry={() => void cal.refetch()} />
      ) : (
        <>
          <p className="mb-2 text-xs text-muted">
            Times are in your browser's zone; a task runs in the zone of its
            site or organization. Shaded lines are maintenance windows that
            allow tasks, in their site's zone. A yellow chip will be skipped.
          </p>
          <div
            className="grid grid-cols-7 gap-px overflow-hidden rounded-lg border border-line bg-line text-xs"
            role="grid"
            aria-label={`Scheduled tasks in ${title}`}
          >
            {["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"].map((d) => (
              <div
                key={d}
                className="bg-surface px-2 py-1 font-medium text-muted"
                role="columnheader"
              >
                {d}
              </div>
            ))}
            {weeks.flat().map((day) => {
              const cell = byDay.get(dayKey(day));
              const inMonth = day.getMonth() === cursor.month;
              return (
                <div
                  key={day.toISOString()}
                  role="gridcell"
                  className={`min-h-24 bg-surface p-1 ${inMonth ? "" : "opacity-50"} ${dayKey(day) === today ? "ring-1 ring-inset ring-accent" : ""}`}
                >
                  <div className="mb-1 text-muted">{day.getDate()}</div>
                  {cell?.windows.map((w) => (
                    <div
                      key={`${w.windowId}-${w.start}`}
                      className="mb-0.5 truncate rounded bg-hover px-1 text-muted"
                      title={`${w.siteName}: ${w.name}`}
                    >
                      {w.siteName}: {w.name} {hm(w.start)}-{hm(w.end)}
                      {!w.enabled && " (off)"}
                    </div>
                  ))}
                  {cell?.entries.slice(0, 6).map((e) => (
                    <button
                      key={`${e.kind}-${e.taskId}-${e.at}`}
                      type="button"
                      disabled={e.kind !== "run"}
                      onClick={() => setReport(e)}
                      title={`${e.taskName}${e.organizationName ? ` (${e.organizationName}${e.siteName ? ` / ${e.siteName}` : ""})` : ""}${entryNote(e) ? `. ${entryNote(e)}` : ""}`}
                      className="mb-0.5 block w-full text-left disabled:cursor-default"
                    >
                      <Badge
                        tone={entryTone(e)}
                        className="w-full justify-start truncate"
                      >
                        {hm(e.at)} {e.taskName}
                      </Badge>
                    </button>
                  ))}
                  {cell && cell.entries.length > 6 && (
                    <div className="text-muted">
                      +{plural(cell.entries.length - 6, "more run")}
                    </div>
                  )}
                </div>
              );
            })}
          </div>
        </>
      )}
      {report?.runId && (
        <RunReportDialog
          taskId={report.taskId}
          taskName={report.taskName}
          runId={report.runId}
          onClose={() => setReport(null)}
        />
      )}
    </div>
  );
}
