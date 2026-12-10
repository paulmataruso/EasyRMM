import { useCallback, useEffect, useMemo, useRef, useState, type FormEvent } from "react";
import { Link } from "react-router";
import { Pause, Play, Radio, Trash2 } from "lucide-react";
import { api, apiUrl } from "../../api/client";
import type { FleetLogEvent, LogSearch } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Alert, Badge, Button, Card, EmptyState, Field, Input, type Tone } from "../../components/ui";
import { LogEventRow } from "../devices/LogEventRow";
import { filterParams, spanRange, useLogFilters } from "./logFilters";

/** The most events a live view keeps; older ones fall off the end. */
export const RING = 5000;
/** How many rows are drawn at once; the rest wait behind "Show more". */
const WINDOW = 300;

type Status = "connecting" | "live" | "reconnecting" | "failed";
const STATUS: Record<Status, { text: string; tone: Tone }> = {
  connecting: { text: "Connecting", tone: "info" },
  live: { text: "Live", tone: "ok" },
  reconnecting: { text: "Reconnecting", tone: "warn" },
  failed: { text: "Not connected", tone: "danger" },
};

/** One event's identity, so that an event that arrives live and in the first look back is shown once. */
export const eventKey = (e: FleetLogEvent) => `${e.deviceId}|${e.time}|${e.source}|${e.id ?? ""}|${e.message}`;

/** Newest first, no repeats, at most RING. Pure, for the tests. */
export function mergeEvents(current: FleetLogEvent[], incoming: FleetLogEvent[]): FleetLogEvent[] {
  const seen = new Set(current.map(eventKey));
  const fresh = incoming.filter((e) => {
    const k = eventKey(e);
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });
  if (fresh.length === 0) return current;
  return [...fresh, ...current].sort((a, b) => Date.parse(b.time) - Date.parse(a.time)).slice(0, RING);
}

/**
 * Live: the events computers send, as they arrive, under the filters of the other views (the tree on the left, and
 * time-less ones: system, application, source, severity, text). The browser holds one server-sent event stream; the
 * server sends what its caller may read and the filters pass, with command lines only for those who may see them.
 * While a view of a few computers is open their agents send every two seconds. Pause freezes the list while events
 * keep arriving behind it; changing a filter starts a fresh view with the same filters kept in the address.
 */
export function LiveTail() {
  const { values, scope, url } = useLogFilters();
  const { can } = useAuth();
  const text = url.get("q");
  const [draft, setDraft] = useState(text);
  useEffect(() => setDraft(text), [text]);
  const [rows, setRows] = useState<FleetLogEvent[]>([]);
  const [held, setHeld] = useState<FleetLogEvent[]>([]);
  const [paused, setPaused] = useState(false);
  const [status, setStatus] = useState<Status>("connecting");
  const [followed, setFollowed] = useState<number | null>(null);
  const [dropped, setDropped] = useState(0);
  const [shown, setShown] = useState(WINDOW);
  const pausedRef = useRef(false);
  pausedRef.current = paused;

  const params = useMemo(() => {
    const p: Record<string, string> = filterParams({ ...values, span: "" }, scope);
    if (text) p.q = text;
    return p;
  }, [values, scope, text]);
  const key = JSON.stringify(params);

  const take = useCallback((incoming: FleetLogEvent[]) => {
    if (pausedRef.current) setHeld((h) => mergeEvents(h, incoming));
    else setRows((r) => mergeEvents(r, incoming));
  }, []);

  useEffect(() => {
    setRows([]);
    setHeld([]);
    setDropped(0);
    setShown(WINDOW);
    setFollowed(null);
    setStatus("connecting");
    if (typeof EventSource === "undefined") {
      setStatus("failed");
      return;
    }
    const es = new EventSource(apiUrl("/logs/stream", params));
    es.addEventListener("ready", (e) => {
      setStatus("live");
      try {
        setFollowed((JSON.parse((e as MessageEvent<string>).data) as { followed: number }).followed);
      } catch {
        setFollowed(null);
      }
    });
    es.addEventListener("events", (e) => {
      setStatus("live");
      try {
        take(JSON.parse((e as MessageEvent<string>).data) as FleetLogEvent[]);
      } catch {
        /* a frame that is not events is ignored */
      }
    });
    es.addEventListener("dropped", (e) => {
      try {
        setDropped((d) => d + (JSON.parse((e as MessageEvent<string>).data) as { events: number }).events);
      } catch {
        /* ignored */
      }
    });
    // The browser reconnects by itself unless the server refused the request.
    es.onerror = () => setStatus(es.readyState === EventSource.CLOSED ? "failed" : "reconnecting");

    // A look back at the last ten minutes, so that the view starts with something.
    let cancelled = false;
    const back = spanRange("1h");
    const since = new Date(Date.now() - 10 * 60_000).toISOString();
    api
      .post<LogSearch>("/logs/searches", {
        since: since > back.since ? since : back.since,
        until: back.until,
        limit: 100,
        organizations: params.organizations ? [params.organizations] : undefined,
        sites: params.sites ? [params.sites] : undefined,
        devices: params.devices ? [params.devices] : undefined,
        sources: params.sources ? [params.sources] : undefined,
        os: params.os,
        apps: params.apps ? [params.apps] : undefined,
        levels: params.levels ? [params.levels] : undefined,
        q: params.q,
      })
      .then((s) => {
        if (!cancelled && s.status === "done") take(s.items);
        // The look back is not one of the person's searches to keep.
        api.del(`/logs/searches/${encodeURIComponent(s.id)}`).catch(() => undefined);
      })
      .catch(() => undefined);
    return () => {
      cancelled = true;
      es.close();
    };
    // key stands for params.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key, take]);

  function resume() {
    setPaused(false);
    setRows((r) => mergeEvents(r, held));
    setHeld([]);
  }

  function apply(e: FormEvent) {
    e.preventDefault();
    url.set({ q: draft.trim() });
  }

  const s = STATUS[status];
  const visible = rows.slice(0, shown);
  return (
    <div className="flex flex-col gap-3">
      <form onSubmit={apply} className="flex flex-wrap items-end gap-3" role="search" aria-label="Filter the live view by text">
        <Field label="Text" htmlFor="live-text" hint="Any field you may see" className="min-w-56 flex-1">
          <Input id="live-text" type="search" value={draft} maxLength={200} onChange={(e) => setDraft(e.target.value)} />
        </Field>
        <Button type="submit" variant="secondary">
          Apply
        </Button>
        <div className="flex items-center gap-2">
          <Badge tone={s.tone} icon={<Radio className="size-3" aria-hidden />}>
            {s.text}
          </Badge>
          {paused ? (
            <Button variant="primary" icon={<Play className="size-3.5" aria-hidden />} onClick={resume}>
              Resume{held.length ? ` (${held.length.toLocaleString()} waiting)` : ""}
            </Button>
          ) : (
            <Button variant="secondary" icon={<Pause className="size-3.5" aria-hidden />} onClick={() => setPaused(true)}>
              Pause
            </Button>
          )}
          <Button
            variant="ghost"
            icon={<Trash2 className="size-3.5" aria-hidden />}
            onClick={() => {
              setRows([]);
              setHeld([]);
            }}
          >
            Clear
          </Button>
        </div>
      </form>
      <p className="text-sm text-muted" role="status">
        {followed === null
          ? "Waiting for the connection."
          : followed > 0
            ? `Following ${followed} ${followed === 1 ? "computer" : "computers"}: they send every two seconds while this view is open.`
            : "Events appear as each computer sends them, about once a minute. Choose a computer, or a site or organization with up to 25 computers, to see them within seconds."}
      </p>
      {status === "failed" && (
        <Alert tone="danger">
          The live view could not connect. {can("log.view") ? "Reload the page to try again; if it keeps failing, the log store may be down." : "You do not hold log.view."}
        </Alert>
      )}
      {dropped > 0 && (
        <Alert tone="warn">
          {dropped.toLocaleString()} events were not shown because the view could not keep up. Narrow the filters, or search for them.
        </Alert>
      )}
      <Card title={`${rows.length.toLocaleString()} ${rows.length === 1 ? "event" : "events"}${rows.length >= RING ? ` (the newest ${RING.toLocaleString()})` : ""}`} padded={false}>
        {rows.length === 0 ? (
          <EmptyState title="Waiting for events" icon={<Radio className="size-8" aria-hidden />}>
            Events that match the filters appear here as they arrive. The filters stay in the address, so you can bookmark this view.
          </EmptyState>
        ) : (
          <ul className="divide-y divide-line" aria-label="Live events" aria-live={paused ? "off" : "polite"} aria-relevant="additions">
            {visible.map((e) => (
              <LogEventRow
                key={eventKey(e)}
                event={e}
                where={
                  <span className="text-xs text-subtle">
                    {can("device.view") ? (
                      <Link to={`/devices/${e.deviceId}`} className="font-medium text-fg hover:underline">
                        {e.deviceName}
                      </Link>
                    ) : (
                      e.deviceName
                    )}{" "}
                    · {e.organizationName} / {e.siteName}
                  </span>
                }
              />
            ))}
          </ul>
        )}
        {rows.length > shown && (
          <div className="flex justify-center p-3">
            <Button variant="secondary" onClick={() => setShown((n) => n + WINDOW)}>
              Show more ({(rows.length - shown).toLocaleString()} older)
            </Button>
          </div>
        )}
      </Card>
    </div>
  );
}
