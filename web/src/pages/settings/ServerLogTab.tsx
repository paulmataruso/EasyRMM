import { useEffect, useState } from "react";
import { ChevronRight, FileCode2 } from "lucide-react";
import { useApi } from "../../api/hooks";
import type { ServerLogLine, ServerLogPage } from "../../api/types";
import { SearchInput } from "../../components/Filters";
import { Alert, Badge, Button, EmptyState, ErrorState, Field, Input, Mono, Select, Spinner, TableWrap, Toolbar } from "../../components/ui";
import { formatNumber } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";

/** How often Follow asks for new lines. */
export const FOLLOW_EVERY_MS = 4_000;

const TONES = { debug: "neutral", info: "neutral", warn: "warn", error: "danger" } as const;
const LEVEL_LABELS = { debug: "Debug", info: "Info", warn: "Warning", error: "Error" } as const;

/** A log line's time, to the second. */
const at = (value: string) => new Date(value).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "medium" });

/** A datetime-local value (the browser's zone) as the time the server reads; nothing for an unfinished one. */
const instant = (local: string) => {
  const d = new Date(local);
  return local && !Number.isNaN(d.getTime()) ? d.toISOString() : undefined;
};

/** The server's own log (ADR-0124), for super administrators. Web requests that worked are hidden until asked for. */
export function ServerLogTab() {
  const url = useUrlState();
  const level = url.get("level", "all");
  const q = url.get("q");
  const showRoutine = url.get("routine") === "show";
  const requestId = url.get("requestId");
  const from = url.get("from");
  const to = url.get("to");
  const before = url.get("before");
  const [follow, setFollow] = useState(false);

  // One request's lines are all of them, whatever the other switches say.
  const list = useApi<ServerLogPage>(
    "/server-log",
    {
      level: requestId ? "all" : level,
      routine: requestId || showRoutine ? "show" : "hide",
      requestId,
      q,
      from: instant(from),
      to: instant(to),
      before,
      limit: 200,
    },
    { keepPrevious: true },
  );
  const { refetch } = list;
  const following = follow && !before;
  useEffect(() => {
    if (!following) return;
    const t = window.setInterval(() => {
      // Only while someone can be looking at the newest lines.
      if (document.visibilityState === "visible" && (document.getElementById("main")?.scrollTop ?? 0) < 40) void refetch();
    }, FOLLOW_EVERY_MS);
    return () => window.clearInterval(t);
  }, [following, refetch]);

  const filtered = Boolean(level !== "all" || q || requestId || from || to);
  const set = (changes: Record<string, string | null>) => url.set({ ...changes, before: null });
  const items = list.data?.items ?? [];

  return (
    <>
      <Toolbar>
        <Field label="Level" htmlFor="log-level" className="min-w-40">
          <Select id="log-level" value={level} disabled={Boolean(requestId)} onChange={(e) => set({ level: e.target.value === "all" ? null : e.target.value })}>
            <option value="all">Everything</option>
            <option value="warnings">Warnings and errors</option>
            <option value="errors">Errors</option>
          </Select>
        </Field>
        <SearchInput value={q} onChange={(v) => set({ q: v })} placeholder="Message, path or value" />
        <Field label="From" htmlFor="log-from">
          <Input id="log-from" type="datetime-local" value={from} onChange={(e) => set({ from: e.target.value })} />
        </Field>
        <Field label="To" htmlFor="log-to">
          <Input id="log-to" type="datetime-local" value={to} onChange={(e) => set({ to: e.target.value })} />
        </Field>
        {filtered && (
          <Button variant="ghost" className="mb-0.5" onClick={() => set({ level: null, q: null, requestId: null, from: null, to: null })}>
            Clear filters
          </Button>
        )}
      </Toolbar>
      <div className="mb-3 flex flex-wrap items-center gap-x-5 gap-y-1 text-sm">
        <label className="flex items-center gap-2">
          <input type="checkbox" checked={!showRoutine} disabled={Boolean(requestId)} onChange={(e) => set({ routine: e.target.checked ? null : "show" })} />
          Hide routine web requests
        </label>
        <label className="flex items-center gap-2">
          <input type="checkbox" checked={following} disabled={Boolean(before)} onChange={(e) => setFollow(e.target.checked)} />
          Follow
        </label>
      </div>
      {requestId && (
        <p className="mb-3 text-xs text-muted">
          Showing every line of request <Mono>{requestId}</Mono>.{" "}
          <button type="button" className="text-accent hover:underline" onClick={() => set({ requestId: null })}>
            Show all requests
          </button>
        </p>
      )}
      {list.data && list.data.dropped.count > 0 && (
        <Alert tone="warn" title="Some lines are missing" className="mb-3">
          {formatNumber(list.data.dropped.count)} {list.data.dropped.count === 1 ? "line has" : "lines have"} not been stored since{" "}
          {at(list.data.dropped.since ?? "")}: the server logged faster than the database took them, or the database was away.
        </Alert>
      )}

      {list.isPending ? (
        <Spinner />
      ) : list.isError && !list.data ? (
        <ErrorState error={list.error} onRetry={() => void refetch()} />
      ) : items.length === 0 ? (
        <EmptyState title={filtered ? "No lines match these filters" : showRoutine ? "Nothing logged yet" : "Nothing but routine web requests"} icon={<FileCode2 className="size-8" aria-hidden />} />
      ) : (
        <>
          {list.isError && <ErrorState error={list.error} onRetry={() => void refetch()} />}
          <TableWrap>
            <table className="table-base">
              <thead>
                <tr>
                  <th>When</th>
                  <th>Level</th>
                  <th>Message</th>
                  <th>Request</th>
                  <th>Details</th>
                </tr>
              </thead>
              <tbody>
                {items.map((l) => (
                  <Line key={l.id} line={l} onRequest={(id) => set({ requestId: id })} />
                ))}
              </tbody>
            </table>
          </TableWrap>
          <nav className="mt-3 flex items-center justify-between gap-2 text-sm text-muted" aria-label="Pagination">
            <span>
              {formatNumber(items.length)} lines{before ? ", older page" : ", newest first"}
            </span>
            <div className="flex items-center gap-1">
              {before && (
                <Button size="sm" variant="ghost" onClick={() => url.set({ before: null })}>
                  Newest
                </Button>
              )}
              {list.data?.next && (
                <Button size="sm" variant="ghost" onClick={() => url.set({ before: list.data.next })}>
                  Older lines
                  <ChevronRight className="size-4" aria-hidden />
                </Button>
              )}
            </div>
          </nav>
        </>
      )}
      {list.data && (
        <p className="mt-3 text-xs text-muted">
          Lines are kept {list.data.retentionDays} days, at most {formatNumber(list.data.maxLines)} of them.
        </p>
      )}
    </>
  );
}

function Line({ line: l, onRequest }: { line: ServerLogLine; onRequest: (id: string) => void }) {
  const attrs = Object.keys(l.attrs).length > 0;
  return (
    <tr className="align-top">
      <td className="whitespace-nowrap">{at(l.at)}</td>
      <td>
        <Badge tone={TONES[l.level]}>{LEVEL_LABELS[l.level]}</Badge>
      </td>
      <td className="max-w-md break-words">{l.message}</td>
      <td className="max-w-sm">
        {l.path && (
          <span className="block font-mono text-xs break-all">
            {l.method} {l.path}
          </span>
        )}
        {l.status !== undefined && (
          <span className="mr-2 text-xs text-muted">
            {l.status}
            {l.durationMs !== undefined && ` in ${formatNumber(l.durationMs)} ms`}
          </span>
        )}
        {l.requestId && (
          <button type="button" className="font-mono text-xs text-accent hover:underline" title="Show this request's lines" onClick={() => onRequest(l.requestId!)}>
            {l.requestId}
          </button>
        )}
      </td>
      <td className="max-w-md">
        {attrs ? (
          <details className="group">
            <summary className="inline-flex cursor-pointer list-none items-center gap-0.5 text-xs text-accent [&::-webkit-details-marker]:hidden">
              <ChevronRight className="size-3.5 transition-transform group-open:rotate-90" aria-hidden />
              Show
            </summary>
            <pre className="mt-1 max-h-64 overflow-auto rounded-md bg-raised p-2 font-mono text-xs whitespace-pre-wrap">{JSON.stringify(l.attrs, null, 2)}</pre>
          </details>
        ) : (
          <span className="text-muted">—</span>
        )}
      </td>
    </tr>
  );
}
