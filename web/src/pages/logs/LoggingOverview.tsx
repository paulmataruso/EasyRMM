import { useMemo } from "react";
import { Link } from "react-router";
import { useApi } from "../../api/hooks";
import type { LogOverview } from "../../api/types";
import { Alert, Card, EmptyState, Spinner, StatTile } from "../../components/ui";
import { errorMessage } from "../../api/client";
import { formatDateTime } from "../../lib/format";
import { collectedSourceName } from "../devices/collectedLogsText";
import { appLabel, filterParams, spanRange, useLogFilters } from "./logFilters";

const LEVELS = [
  { level: "error", label: "Error", color: "var(--color-danger)" },
  { level: "warn", label: "Warning", color: "var(--color-warn)" },
  { level: "info", label: "Information", color: "var(--color-info)" },
  { level: "debug", label: "Debug", color: "var(--color-subtle)" },
] as const;

/** The filters, the range and the scope of a view as the overview's request. */
export function useOverview() {
  const { values, scope } = useLogFilters();
  // The range is rounded to the minute so that the request is stable while someone looks.
  const range = useMemo(() => spanRange(values.span, new Date(Math.floor(Date.now() / 60_000) * 60_000)), [values.span]);
  const params = { ...filterParams(values, scope), ...range };
  return useApi<LogOverview>("/logs/overview", params, { keepPrevious: true, refetchInterval: 60_000 });
}

/** The whole count: 1,234,567 as 1.2M. */
export function compact(n: number): string {
  if (n >= 1e9) return `${(n / 1e9).toFixed(1)}B`;
  if (n >= 1e6) return `${(n / 1e6).toFixed(1)}M`;
  if (n >= 1e4) return `${(n / 1e3).toFixed(0)}k`;
  return n.toLocaleString();
}

/**
 * Events over time, one bar for each hour (or day, for a long range) with its levels stacked: a legend names each
 * level, every bar has its numbers as a tooltip, and the same numbers are in a table for assistive technology. It
 * draws from the hourly facts the server keeps, never from the events.
 */
export function VolumeChart({ overview: o }: { overview: LogOverview }) {
  const bars = useMemo(() => {
    const step = o.bucket === "day" ? 86_400_000 : 3_600_000;
    const from = Math.floor(Date.parse(o.since) / step) * step;
    const to = Math.ceil(Date.parse(o.until) / step) * step;
    const n = Math.max(1, Math.min(400, Math.round((to - from) / step)));
    const by = new Map<number, Record<string, number>>();
    for (const p of o.series) {
      const t = Math.floor(Date.parse(p.time) / step) * step;
      by.set(t, { ...(by.get(t) ?? {}), [p.level]: (by.get(t)?.[p.level] ?? 0) + p.events });
    }
    return Array.from({ length: n }, (_, i) => {
      const t = from + i * step;
      const counts = by.get(t) ?? {};
      return { t, counts, total: LEVELS.reduce((s, l) => s + (counts[l.level] ?? 0), 0) };
    });
  }, [o]);
  const max = Math.max(1, ...bars.map((b) => b.total));
  const W = 720;
  const H = 160;
  const gap = bars.length > 120 ? 0 : 1;
  const bw = W / bars.length;
  const when = (t: number) => (o.bucket === "day" ? new Date(t).toLocaleDateString() : new Date(t).toLocaleString([], { dateStyle: "short", timeStyle: "short" }));
  return (
    <figure className="m-0">
      <svg viewBox={`0 0 ${W} ${H + 18}`} role="img" aria-label={`Events by ${o.bucket}, ${o.total.toLocaleString()} in all`} className="h-48 w-full">
        <line x1="0" x2={W} y1={H} y2={H} stroke="var(--color-line)" />
        <text x="2" y="10" fontSize="10" fill="var(--color-subtle)">
          {compact(max)}
        </text>
        {bars.map((b, i) => {
          let y = H;
          return (
            <g key={b.t}>
              <title>{`${when(b.t)}: ${b.total.toLocaleString()} events`}</title>
              {LEVELS.map((l) => {
                const v = b.counts[l.level] ?? 0;
                if (!v) return null;
                const h = Math.max(1, (v / max) * (H - 14));
                y -= h;
                return <rect key={l.level} x={i * bw} y={y} width={Math.max(1, bw - gap)} height={h} fill={l.color} />;
              })}
            </g>
          );
        })}
        <text x="2" y={H + 13} fontSize="10" fill="var(--color-subtle)">
          {when(bars[0]?.t ?? 0)}
        </text>
        <text x={W - 2} y={H + 13} fontSize="10" textAnchor="end" fill="var(--color-subtle)">
          {when(bars[bars.length - 1]?.t ?? 0)}
        </text>
      </svg>
      <figcaption className="flex flex-wrap gap-x-4 gap-y-1 text-xs text-muted">
        {LEVELS.map((l) => (
          <span key={l.level} className="inline-flex items-center gap-1.5">
            <span aria-hidden className="inline-block size-2.5 rounded-sm" style={{ background: l.color }} />
            {l.label} {(o.levels[l.level] ?? 0).toLocaleString()}
          </span>
        ))}
      </figcaption>
      <table className="sr-only">
        <caption>Events by {o.bucket}</caption>
        <thead>
          <tr>
            <th>Time</th>
            {LEVELS.map((l) => (
              <th key={l.level}>{l.label}</th>
            ))}
          </tr>
        </thead>
        <tbody>
          {bars
            .filter((b) => b.total > 0)
            .map((b) => (
              <tr key={b.t}>
                <td>{when(b.t)}</td>
                {LEVELS.map((l) => (
                  <td key={l.level}>{b.counts[l.level] ?? 0}</td>
                ))}
              </tr>
            ))}
        </tbody>
      </table>
    </figure>
  );
}

/** A list of names with a bar for each count; the numbers are in the text, the bar only helps the eye. */
function BarList({ rows, empty }: { rows: Array<{ key: string; label: React.ReactNode; value: number; note?: string }>; empty: string }) {
  const max = Math.max(1, ...rows.map((r) => r.value));
  if (rows.length === 0) return <p className="px-3 py-4 text-sm text-muted">{empty}</p>;
  return (
    <ul className="divide-y divide-line">
      {rows.map((r) => (
        <li key={r.key} className="relative px-3 py-1.5 text-sm">
          <span aria-hidden className="absolute inset-y-1 left-0 rounded-r bg-accent-soft" style={{ width: `${(r.value / max) * 100}%` }} />
          <span className="relative flex items-baseline justify-between gap-3">
            <span className="min-w-0 truncate">{r.label}</span>
            <span className="shrink-0 tabular-nums text-muted">
              {r.value.toLocaleString()}
              {r.note ? ` · ${r.note}` : ""}
            </span>
          </span>
        </li>
      ))}
    </ul>
  );
}

/**
 * Overview: how much the computers logged and where it came from (ADR-0060 amendment). Everything here is from the
 * hourly facts, so a month of a large fleet answers at once. Names open the search (or the live view) with that
 * filter set.
 */
export function LoggingOverview() {
  const q = useOverview();
  const { values, url } = useLogFilters();
  const o = q.data;
  const topSources = o?.sources.slice(0, 10) ?? [];
  const link = (view: string, extra: Record<string, string>) => {
    const p = new URLSearchParams(url.params);
    p.set("view", view);
    for (const [k, v] of Object.entries(extra)) p.set(k, v);
    return `?${p.toString()}`;
  };
  if (q.isError) return <Alert tone="danger">{errorMessage(q.error)}</Alert>;
  if (!o) return <Spinner label="Reading the overview" />;
  if (o.total === 0)
    return (
      <EmptyState title="No logs in this range">
        Nothing was collected for {values.app || values.source || "this scope"} in the last {values.span}. Logs arrive about a minute after a computer sends them; try a longer range or another scope.
      </EmptyState>
    );
  const attention = (o.levels.error ?? 0) + (o.levels.warn ?? 0);
  return (
    <div className="flex flex-col gap-4">
      <div className="grid grid-cols-2 gap-3 md:grid-cols-4">
        <StatTile label="Events" value={compact(o.total)} hint={`${formatDateTime(o.since)} to ${formatDateTime(o.until)}`} />
        <StatTile label="Errors" value={compact(o.levels.error ?? 0)} hint={`${compact(o.levels.warn ?? 0)} warnings`} />
        <StatTile label="Needing a look" value={`${o.total ? Math.round((attention / o.total) * 100) : 0}%`} hint="warnings and errors" />
        <StatTile label="Applications found" value={o.apps.length} hint={`${o.sources.length} sources`} />
      </div>
      <Card title="Events over time" padded>
        <VolumeChart overview={o} />
      </Card>
      <div className="grid gap-4 lg:grid-cols-2">
        <Card title="Busiest sources" padded={false}>
          <BarList
            empty="No sources."
            rows={topSources.map((s) => ({
              key: s.source,
              label: (
                <Link className="text-fg hover:underline" to={link("search", { source: s.source })}>
                  {collectedSourceName(s.source)}
                </Link>
              ),
              value: s.events,
              note: s.errors ? `${compact(s.errors)} errors` : undefined,
            }))}
          />
        </Card>
        <Card title="Busiest computers" padded={false}>
          <BarList
            empty="No computers."
            rows={o.devices.slice(0, 10).map((d) => ({
              key: d.deviceId,
              label: (
                <Link className="text-fg hover:underline" to={link("search", { deviceId: d.deviceId })}>
                  {d.name ?? d.deviceId}
                </Link>
              ),
              value: d.events,
              note: d.errors ? `${compact(d.errors)} errors` : undefined,
            }))}
          />
        </Card>
        <Card title="Applications" padded={false}>
          <BarList
            empty="No application logs were found. EasyRMM finds installed services such as nginx, Apache, BIND, DHCP, Docker, IIS and DNS by itself."
            rows={o.apps.slice(0, 10).map((a) => ({
              key: a.app,
              label: (
                <Link className="text-fg hover:underline" to={link("search", { app: a.app })}>
                  {appLabel(a.app)}
                </Link>
              ),
              value: a.events,
              note: a.errors ? `${compact(a.errors)} errors` : undefined,
            }))}
          />
        </Card>
        <Card title="Commonest event codes" padded={false}>
          {o.codesSkipped ? (
            <p className="px-3 py-4 text-sm text-muted">Codes are counted for ranges up to 14 days. Choose a shorter range.</p>
          ) : (
            <BarList empty="No coded events." rows={o.codes.map((c) => ({ key: c.code, label: <span className="font-mono">{c.code}</span>, value: c.events }))} />
          )}
        </Card>
      </div>
    </div>
  );
}
