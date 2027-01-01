import { useCallback, useEffect, useId, useRef, useState, type FormEvent } from "react";
import { Link } from "react-router";
import { Download, ScrollText, Square, Trash2 } from "lucide-react";
import { api, apiUrl, ApiError, errorMessage } from "../../api/client";
import { useAuth } from "../../auth/AuthContext";
import type { FleetLogEvent, LogSearch, LogSearchQuery } from "../../api/types";
import { Alert, Badge, Button, Card, EmptyState, ErrorState, Field, Input, PageHeader, Select, Spinner, Tabs, Toolbar, type Tone } from "../../components/ui";
import { DeviceScope, OrganizationSelect, SiteSelect } from "../../components/Filters";
import { formatDateTime, plural } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { COLLECTED_SPANS, DEFAULT_COLLECTED_SPAN, collectedSourceName } from "../devices/collectedLogsText";
import { LogEventRow } from "../devices/LogEventRow";
import { LiveTail } from "./LiveTail";
import { LoggingApps, LoggingDevices } from "./LoggingApps";
import { LoggingOverview } from "./LoggingOverview";
import { FilterBar, MAX_LOG_DEVICES, appLabel, useFacets, useGroupScope, useLogFilters as useLogFiltersForPage, type LogFilterValues, type LogScope } from "./logFilters";
import { ScopeNote } from "../../components/ScopeNote";

const POLL_MS = 1_500;
const PAGE = 200;

const STATUS_TONE: Record<LogSearch["status"], Tone> = { running: "info", done: "ok", failed: "danger", canceled: "neutral" };
const STATUS_TEXT: Record<LogSearch["status"], string> = { running: "Searching", done: "Done", failed: "Failed", canceled: "Stopped" };

interface Form {
  span: string;
  from: string;
  to: string;
  source: string;
  os: string;
  app: string;
  level: string;
  codes: string;
  user: string;
  address: string;
  process: string;
  hash: string;
  service: string;
  q: string;
}

const BLANK: Form = { span: DEFAULT_COLLECTED_SPAN, from: "", to: "", source: "", os: "", app: "", level: "", codes: "", user: "", address: "", process: "", hash: "", service: "", q: "" };

/** The request a form and the scope in the URL make; null with the reason when the range is not usable. */
export function buildQuery(f: Form, scope: LogScope, now = new Date()): LogSearchQuery | string {
  let since: Date;
  let until: Date;
  if (f.span === "custom") {
    since = new Date(f.from);
    until = f.to ? new Date(f.to) : now;
    if (Number.isNaN(since.getTime()) || Number.isNaN(until.getTime())) return "Choose a start for the range.";
    if (since >= until) return "The range must start before it ends.";
  } else {
    const span = COLLECTED_SPANS.find((s) => s.value === f.span) ?? COLLECTED_SPANS[2];
    until = now;
    since = new Date(now.getTime() - span.hours * 3_600_000);
  }
  const q: LogSearchQuery = { since: since.toISOString(), until: until.toISOString() };
  if (scope.deviceId) q.devices = [scope.deviceId];
  else if (scope.groupDevices) q.devices = scope.groupDevices;
  else if (scope.siteId) q.sites = [scope.siteId];
  else if (scope.organizationId) q.organizations = [scope.organizationId];
  if (f.source) q.sources = [f.source];
  if (f.os) q.os = f.os;
  if (f.app) q.apps = [f.app];
  if (f.level) q.levels = [f.level as "debug" | "info" | "warn" | "error"];
  const codes = f.codes.split(/[\s,]+/).filter(Boolean);
  if (codes.length) q.codes = codes;
  for (const k of ["user", "address", "process", "hash", "service"] as const) if (f[k].trim()) q[k] = f[k].trim();
  if (f.q.trim()) q.q = f.q.trim();
  return q;
}

/**
 * Search (ADR-0060, Searching and viewing): a search of the collected logs of every computer the person may read,
 * narrowed by the tree on the left or the filters here. A search that finishes in ten seconds shows its events; one that
 * needs longer goes on in the background, with its progress, and is kept in "Your searches" with its results for an
 * hour. Export gives up to 100,000 events as CSV or JSON lines. Reading needs log.view; command lines and script text
 * show only for log.view_sensitive.
 */
function SearchTab({ filters }: { filters: LogFilterValues }) {
  const url = useUrlState();
  const facets = useFacets();
  const { scope: filtersScope } = useLogFiltersForPage();
  const organizationId = url.get("organizationId");
  const siteId = url.get("siteId");
  const deviceId = url.get("deviceId");
  const searchId = url.get("search");
  const [form, setForm] = useState<Form>(() => ({
    ...BLANK,
    span: filters.span,
    source: filters.source,
    os: filters.os,
    app: filters.app,
    level: filters.level,
    q: url.get("q"),
  }));
  const [more, setMore] = useState(false);
  const [problem, setProblem] = useState<string | null>(null);
  const [starting, setStarting] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [active, setActive] = useState<LogSearch | null>(null);
  const [items, setItems] = useState<FleetLogEvent[]>([]);
  const [loadingMore, setLoadingMore] = useState(false);
  const [mine, setMine] = useState<LogSearch[]>([]);
  const ids = { span: useId(), source: useId(), os: useId(), app: useId(), level: useId(), codes: useId(), user: useId(), address: useId(), process: useId(), hash: useId(), service: useId(), q: useId(), from: useId(), to: useId() };
  const set = (patch: Partial<Form>) => setForm((f) => ({ ...f, ...patch }));

  const refreshMine = useCallback(() => {
    api
      .get<{ items: LogSearch[] }>("/logs/searches")
      .then((r) => setMine(r.items))
      .catch(() => undefined);
  }, []);
  useEffect(refreshMine, [refreshMine, active?.status, active?.id]);

  /** Makes a search the one on show. */
  const show = useCallback((s: LogSearch) => {
    setActive(s);
    setItems(s.items);
  }, []);

  // Open the search the URL names (a reload, or a link from the list).
  const shown = useRef<string | null>(null);
  useEffect(() => {
    if (!searchId || shown.current === searchId) return;
    shown.current = searchId;
    api
      .get<LogSearch>(`/logs/searches/${encodeURIComponent(searchId)}`, { limit: PAGE })
      .then(show)
      .catch((e: unknown) => {
        if (e instanceof ApiError && e.status === 404) url.set({ search: null });
        else setError(e);
      });
  }, [searchId, show, url]);

  // A running search is asked about until it is done.
  useEffect(() => {
    if (active?.status !== "running") return;
    const id = active.id;
    const timer = setInterval(() => {
      api
        .get<LogSearch>(`/logs/searches/${encodeURIComponent(id)}`, { limit: PAGE })
        .then((s) => {
          setActive((cur) => (cur?.id === id ? s : cur));
          if (s.status !== "running") setItems(s.items);
        })
        .catch((e: unknown) => {
          if (e instanceof ApiError && e.status === 404) {
            setActive(null);
            url.set({ search: null });
          }
        });
    }, POLL_MS);
    return () => clearInterval(timer);
  }, [active?.id, active?.status, url]);

  function submit(e: FormEvent) {
    e.preventDefault();
    const q = buildQuery(form, filtersScope);
    if (typeof q === "string") {
      setProblem(q);
      return;
    }
    setProblem(null);
    setError(null);
    // The other views read the same filters from the address.
    url.set({ span: form.span === "custom" ? null : form.span, source: form.source, os: form.os, app: form.app, level: form.level, q: form.q.trim() });
    setStarting(true);
    setActive(null);
    setItems([]);
    api
      .post<LogSearch>("/logs/searches", q)
      .then((s) => {
        shown.current = s.id;
        show(s);
        url.set({ search: s.id });
      })
      .catch(setError)
      .finally(() => setStarting(false));
  }

  function stop(id: string) {
    api
      .del(`/logs/searches/${encodeURIComponent(id)}`)
      .catch(() => undefined)
      .finally(() => {
        if (active?.id === id) {
          setActive(null);
          setItems([]);
          shown.current = null;
          url.set({ search: null });
        }
        refreshMine();
      });
  }

  function older() {
    if (!active) return;
    setLoadingMore(true);
    api
      .get<LogSearch>(`/logs/searches/${encodeURIComponent(active.id)}`, { offset: items.length, limit: PAGE })
      .then((s) => setItems((cur) => [...cur, ...s.items]))
      .catch(setError)
      .finally(() => setLoadingMore(false));
  }

  if (error instanceof ApiError && error.code === "logs_unavailable") {
    return (
      <>
        <PageHeader title="Logging" />
        <Alert tone="warn" title="The log store is not available">
          EasyRMM works without it, but collected logs cannot be searched until it is back. Ask an administrator to check the log database.
        </Alert>
      </>
    );
  }

  const running = active?.status === "running";
  const scoped = Boolean(organizationId || siteId || deviceId);
  return (
    <>
      <form onSubmit={submit} role="search" aria-label="Search the collected logs" className="mb-4 flex flex-col gap-3 rounded-lg border border-line bg-surface p-3">
        <Toolbar>
          <Field label="Time" htmlFor={ids.span} className="min-w-40">
            <Select id={ids.span} value={form.span} onChange={(e) => set({ span: e.target.value })}>
              {COLLECTED_SPANS.map((s) => (
                <option key={s.value} value={s.value}>
                  {s.label}
                </option>
              ))}
              <option value="custom">Choose a range</option>
            </Select>
          </Field>
          {form.span === "custom" && (
            <>
              <Field label="From" htmlFor={ids.from}>
                <Input id={ids.from} type="datetime-local" value={form.from} onChange={(e) => set({ from: e.target.value })} />
              </Field>
              <Field label="To" htmlFor={ids.to} hint="Empty is now">
                <Input id={ids.to} type="datetime-local" value={form.to} onChange={(e) => set({ to: e.target.value })} />
              </Field>
            </>
          )}
          <OrganizationSelect value={organizationId} onChange={(v) => url.set({ organizationId: v, siteId: null, groupId: null, deviceId: null })} />
          <SiteSelect organizationId={organizationId} value={siteId} onChange={(v) => url.set({ siteId: v, groupId: null, deviceId: null })} />
          {deviceId && <DeviceScope deviceId={deviceId} clearLabel="Search every device" onClear={() => url.set({ deviceId: null })} />}
          <Field label="Source" htmlFor={ids.source} className="min-w-44">
            <Select id={ids.source} value={form.source} onChange={(e) => set({ source: e.target.value })}>
              <option value="">All sources</option>
              {facets.sources.map((s) => (
                <option key={s} value={s}>
                  {collectedSourceName(s)}
                </option>
              ))}
            </Select>
          </Field>
          <Field label="Operating system" htmlFor={ids.os} className="min-w-36">
            <Select id={ids.os} value={form.os} onChange={(e) => set({ os: e.target.value })}>
              <option value="">Any</option>
              <option value="windows">Windows</option>
              <option value="linux">Linux</option>
            </Select>
          </Field>
          <Field label="Application" htmlFor={ids.app} className="min-w-40">
            <Select id={ids.app} value={form.app} onChange={(e) => set({ app: e.target.value })}>
              <option value="">Any</option>
              {facets.apps.map((a) => (
                <option key={a} value={a}>
                  {appLabel(a)}
                </option>
              ))}
              {form.app && !facets.apps.includes(form.app) && <option value={form.app}>{appLabel(form.app)}</option>}
            </Select>
          </Field>
          <Field label="Severity" htmlFor={ids.level} className="min-w-32">
            <Select id={ids.level} value={form.level} onChange={(e) => set({ level: e.target.value })}>
              <option value="">Any level</option>
              <option value="error">Error</option>
              <option value="warn">Warning</option>
              <option value="info">Information</option>
              <option value="debug">Debug</option>
            </Select>
          </Field>
        </Toolbar>
        <Toolbar>
          <Field label="Event codes" htmlFor={ids.codes} hint="Event IDs, such as 4625, 4740" className="min-w-48">
            <Input id={ids.codes} value={form.codes} maxLength={200} onChange={(e) => set({ codes: e.target.value })} />
          </Field>
          <Field label="Text" htmlFor={ids.q} hint="Any field you may see" className="min-w-56 flex-1">
            <Input id={ids.q} type="search" value={form.q} maxLength={200} onChange={(e) => set({ q: e.target.value })} />
          </Field>
          <Button type="button" variant="ghost" aria-expanded={more} onClick={() => setMore((v) => !v)}>
            {more ? "Fewer filters" : "More filters"}
          </Button>
          <Button type="submit" variant="primary" loading={starting}>
            Search
          </Button>
        </Toolbar>
        {more && (
          <Toolbar>
            {(
              [
                ["user", "User", "alice"],
                ["address", "Address", "10.0.0.5"],
                ["process", "Process", "powershell.exe"],
                ["hash", "File hash", ""],
                ["service", "Service or task", "Spooler"],
              ] as const
            ).map(([k, label, hint]) => (
              <Field key={k} label={label} htmlFor={ids[k]} hint={hint ? `For example ${hint}` : undefined} className="min-w-40">
                <Input id={ids[k]} value={form[k]} maxLength={200} onChange={(e) => set({ [k]: e.target.value })} />
              </Field>
            ))}
          </Toolbar>
        )}
        {problem && <p className="text-sm text-danger">{problem}</p>}
      </form>

      {error != null && !(error instanceof ApiError && error.code === "logs_unavailable") && (
        <Alert tone="danger" className="mb-4">
          {error instanceof ApiError && error.code === "searches_running" ? "Two searches are already running. Wait for one to finish, or stop it in Your searches." : errorMessage(error)}
        </Alert>
      )}

      {starting && (
        <div className="flex justify-center p-8">
          <Spinner label="Searching" />
        </div>
      )}

      {running && active && (
        <Alert tone="info" title="Still searching" className="mb-4">
          <p>
            {active.blocksTotal > 0 ? `${active.blocksDone.toLocaleString()} of ${plural(active.blocksTotal, "block")} opened` : "Counting what to open"}
            {active.reached ? `, back to ${formatDateTime(active.reached)}` : ""}. A search that needs more than ten seconds goes on in the background: you may leave this page,
            and find it again in Your searches.
          </p>
          <progress className="my-2 block h-2 w-full" max={Math.max(active.blocksTotal, 1)} value={active.blocksDone} aria-label="Search progress" />
          <Button size="sm" icon={<Square className="size-3.5" aria-hidden />} onClick={() => stop(active.id)}>
            Stop the search
          </Button>
        </Alert>
      )}

      {active && !running && !starting && <Results search={active} items={items} onMore={older} loadingMore={loadingMore} />}

      {!active && !starting && error == null && (
        <EmptyState title="Search the logs" icon={<ScrollText className="size-8" aria-hidden />}>
          Choose what to look for, then Search.{" "}
          {scoped ? "The search covers only what the tree on the left has chosen." : "Without a choice in the tree it covers every computer you may read logs of."}
        </EmptyState>
      )}

      <YourSearches searches={mine} current={active?.id ?? null} onOpen={(id) => {
        shown.current = null;
        url.set({ search: id });
      }} onStop={stop} />
    </>
  );
}

function Results({ search: s, items, onMore, loadingMore }: { search: LogSearch; items: FleetLogEvent[]; onMore: () => void; loadingMore: boolean }) {
  const { can } = useAuth();
  const csv = apiUrl(`/logs/searches/${encodeURIComponent(s.id)}/export`, { format: "csv" });
  const jsonl = apiUrl(`/logs/searches/${encodeURIComponent(s.id)}/export`, { format: "jsonl" });
  if (s.status === "failed") return <Alert tone="danger">{s.error || "The search could not finish."} Try again, or narrow it.</Alert>;
  return (
    <Card
      title={s.status === "canceled" ? "Search stopped" : `${plural(s.total, "event")} found`}
      padded={false}
      actions={
        s.total > 0 && (
          <span className="flex items-center gap-3 text-sm">
            <a className="inline-flex items-center gap-1 text-accent hover:underline" href={csv} download>
              <Download className="size-3.5" aria-hidden /> CSV
            </a>
            <a className="inline-flex items-center gap-1 text-accent hover:underline" href={jsonl} download>
              <Download className="size-3.5" aria-hidden /> JSON lines
            </a>
          </span>
        )
      }
    >
      {(s.truncated || s.more) && (
        <p className="border-b border-line px-3 py-2 text-sm text-muted">
          {s.status === "canceled"
            ? "The search was stopped: these are the newest events it found."
            : s.truncated && s.reached
              ? `This range holds more than one search can open: it got back to ${formatDateTime(s.reached)}. Choose a shorter range, a site or a source.`
              : `The range holds more events than are kept: these are the newest ${s.total.toLocaleString()}. Narrow the search for the rest.`}
        </p>
      )}
      {items.length === 0 ? (
        <EmptyState title="No events match" icon={<ScrollText className="size-8" aria-hidden />}>
          Try another range, fewer filters or a broader scope.
        </EmptyState>
      ) : (
        <ul className="divide-y divide-line" aria-label="Found events">
          {items.map((e, i) => (
            <LogEventRow
              key={`${e.deviceId}-${e.time}-${e.source}-${i}`}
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
      {items.length < s.total && (
        <div className="flex justify-center p-3">
          <Button variant="secondary" onClick={onMore} loading={loadingMore}>
            Show more
          </Button>
        </div>
      )}
      {s.expiresAt && <p className="border-t border-line px-3 py-2 text-xs text-subtle">These results are kept until {formatDateTime(s.expiresAt)}, in Your searches.</p>}
    </Card>
  );
}

/** What a search was for, in a few words. */
function describe(q: LogSearchQuery): string {
  const parts = [`${formatDateTime(q.since)} to ${formatDateTime(q.until)}`];
  if (q.sources?.length) parts.push(q.sources.map(collectedSourceName).join(", "));
  if (q.os) parts.push(q.os === "windows" ? "Windows" : "Linux");
  if (q.apps?.length) parts.push(q.apps.map(appLabel).join(", "));
  if (q.codes?.length) parts.push(`codes ${q.codes.join(", ")}`);
  if (q.levels?.length) parts.push(q.levels.join(", "));
  for (const k of ["user", "address", "process", "hash", "service"] as const) if (q[k]) parts.push(`${k} ${q[k]}`);
  if (q.q) parts.push(`text "${q.q}"`);
  return parts.join(" · ");
}

function YourSearches({ searches, current, onOpen, onStop }: { searches: LogSearch[]; current: string | null; onOpen: (id: string) => void; onStop: (id: string) => void }) {
  if (searches.length === 0) return null;
  return (
    <Card title="Your searches" className="mt-4" padded={false}>
      <p className="px-3 pt-1 pb-2 text-sm text-muted">Searches that take longer than ten seconds go on here. Results are kept for an hour. Two can run at once.</p>
      <ul className="divide-y divide-line" aria-label="Your searches">
        {searches.map((s) => (
          <li key={s.id} className="flex flex-wrap items-center gap-x-3 gap-y-1 px-3 py-2 text-sm">
            <Badge tone={STATUS_TONE[s.status]}>{STATUS_TEXT[s.status]}</Badge>
            <span className="min-w-0 flex-1 break-words">{describe(s.query)}</span>
            <span className="text-xs text-subtle">
              {s.status === "running" ? `${s.blocksDone.toLocaleString()} of ${s.blocksTotal.toLocaleString()} blocks` : plural(s.total, "event")}
            </span>
            {s.id !== current && s.status !== "running" && (
              <Button size="sm" variant="ghost" onClick={() => onOpen(s.id)}>
                Open
              </Button>
            )}
            <Button
              size="sm"
              variant="ghost"
              icon={s.status === "running" ? <Square className="size-3.5" aria-hidden /> : <Trash2 className="size-3.5" aria-hidden />}
              aria-label={`${s.status === "running" ? "Stop" : "Delete"} the search of ${describe(s.query)}`}
              onClick={() => onStop(s.id)}
            >
              {s.status === "running" ? "Stop" : "Delete"}
            </Button>
          </li>
        ))}
      </ul>
    </Card>
  );
}

const VIEWS = ["overview", "search", "live", "apps", "devices"] as const;
type View = (typeof VIEWS)[number];

/**
 * Logging (ADR-0060 amendment): the logs the agents collect from every computer, in one module. Overview draws
 * what the computers logged, Search finds events in any range, Live follows them as they arrive, Applications
 * shows the services the agents found by themselves, and Computers the busiest machines. The tree on the left
 * narrows every view, and so do the filters, which live in the address.
 */
export function LogsPage() {
  const url = useUrlState();
  const { values } = useLogFiltersForPage();
  const group = useGroupScope();
  const raw = url.get("view", "overview");
  const view: View = (VIEWS as readonly string[]).includes(raw) ? (raw as View) : "overview";
  const facets = useFacets();
  return (
    <>
      <PageHeader
        title="Logging"
        subtitle="Everything the collectors read from your computers' own logs: system logs, security logs and the services the agents find installed. Nothing is configured on the computers."
      />
      <Tabs
        tabs={[
          { id: "overview", label: "Overview" },
          { id: "search", label: "Search" },
          { id: "live", label: "Live" },
          { id: "apps", label: "Applications" },
          { id: "devices", label: "Computers" },
        ]}
        active={view}
        onChange={(id) => url.go({ view: id === "overview" ? null : id })}
      />
      {group.state === "narrow" && (
        <ScopeNote>
          Logs of the group {group.name}: {plural(group.devices.length, "computer")}.
        </ScopeNote>
      )}
      {group.state === "tooMany" && (
        <ScopeNote>
          The group {group.name} has more than {MAX_LOG_DEVICES} computers, more than one log request can name, so these are the logs of its whole site.
        </ScopeNote>
      )}
      {group.state === "loading" ? (
        <Spinner />
      ) : group.state === "error" ? (
        <ErrorState error={group.error} />
      ) : group.state === "empty" ? (
        <EmptyState title={`No computers in ${group.name}`}>A group's logs are those of its computers. Choose another part of the tree.</EmptyState>
      ) : (
        <>
      {view !== "search" && (
        <div className="mb-4 rounded-lg border border-line bg-surface p-3">
          <FilterBar facets={facets} hideSpan={view === "live"} />
        </div>
      )}
      {view === "overview" && <LoggingOverview />}
      {view === "search" && <SearchTab filters={values} />}
      {view === "live" && <LiveTail />}
      {view === "apps" && <LoggingApps />}
      {view === "devices" && <LoggingDevices />}
        </>
      )}
    </>
  );
}
