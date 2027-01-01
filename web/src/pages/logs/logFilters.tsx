import { useId, useMemo } from "react";
import { useApi, useList } from "../../api/hooks";
import type { Device, DeviceGroup, LogOverview } from "../../api/types";
import { Field, Select, Toolbar } from "../../components/ui";
import { OrganizationSelect, SiteSelect } from "../../components/Filters";
import { useUrlState } from "../../lib/urlState";
import { COLLECTED_SPANS, DEFAULT_COLLECTED_SPAN, collectedSourceName } from "../devices/collectedLogsText";

/** The system sources the collector always reads (ADR-0060, What is collected). */
export const SYSTEM_SOURCES = [
  "windows.security",
  "windows.system",
  "windows.application",
  "windows.defender",
  "windows.powershell",
  "windows.sysmon",
  "windows.rdp",
  "windows.wmi",
  "windows.hyperv",
  "linux.auth",
  "linux.audit",
  "linux.system",
  "linux.av",
  "linux.file",
];

/** What the filters of every view of the logging module hold; the tree on the left holds organization, site and device. */
export interface LogFilterValues {
  span: string;
  os: string;
  app: string;
  source: string;
  level: string;
}

/** The scope a log request is narrowed to: a device, a group's computers, a site or an organization. */
export interface LogScope {
  organizationId: string;
  siteId: string;
  deviceId: string;
  /** The computers of the chosen group, when a request can name them all. */
  groupDevices?: string[];
}

/** How many computers one log request can name (the server's limit). */
export const MAX_LOG_DEVICES = 200;

/**
 * The log store knows computers, sites and organizations, not groups, so a chosen group is asked for by naming its
 * computers (ADR-0143 M4). "narrow" has them; "empty" is a group with none; "tooMany" cannot be named in one request,
 * so the site is shown and the page says so.
 */
export type GroupScope =
  | { state: "none" | "loading" | "empty" | "tooMany"; name: string; devices?: undefined; error?: undefined }
  | { state: "error"; name: string; devices?: undefined; error: unknown }
  | { state: "narrow"; name: string; devices: string[]; error?: undefined };

export function useGroupScope(): GroupScope {
  const url = useUrlState();
  const groupId = url.get("deviceId") ? "" : url.get("groupId");
  const siteId = url.get("siteId");
  const members = useList<Device>(groupId ? "/devices" : null, { groupId }, { staleTime: 30_000 });
  const groups = useList<DeviceGroup>(groupId && siteId ? `/sites/${siteId}/device-groups` : null, undefined, { staleTime: 30_000 });
  const name = groups.items.find((g) => g.id === groupId)?.name ?? "the group";
  if (!groupId) return { state: "none", name };
  if (members.isError) return { state: "error", name, error: members.error };
  if (!members.data) return { state: "loading", name };
  if (members.items.length === 0) return { state: "empty", name };
  if (members.next || members.items.length > MAX_LOG_DEVICES) return { state: "tooMany", name };
  return { state: "narrow", name, devices: members.items.map((d) => d.id) };
}

export const LEVELS: Array<[string, string]> = [
  ["", "Any severity"],
  ["error", "Error"],
  ["warn", "Warning"],
  ["info", "Information"],
  ["debug", "Debug"],
];

/** The filters in the URL, which every view reads, so that a link or a reload keeps them. */
export function useLogFilters() {
  const url = useUrlState();
  const values: LogFilterValues = {
    span: url.get("span", DEFAULT_COLLECTED_SPAN),
    os: url.get("os"),
    app: url.get("app"),
    source: url.get("source"),
    level: url.get("level"),
  };
  const group = useGroupScope();
  const scope: LogScope = {
    organizationId: url.get("organizationId"),
    siteId: url.get("siteId"),
    deviceId: url.get("deviceId"),
    groupDevices: group.state === "narrow" ? group.devices : undefined,
  };
  return { values, scope, url, set: (patch: Partial<LogFilterValues>) => url.set(patch as Record<string, string>) };
}

/** The range a span stands for, ending at now. */
export function spanRange(span: string, now = new Date()): { since: string; until: string } {
  const s = COLLECTED_SPANS.find((x) => x.value === span) ?? COLLECTED_SPANS[2];
  return { since: new Date(now.getTime() - s.hours * 3_600_000).toISOString(), until: now.toISOString() };
}

/** The scope and filters as the query string the overview and the live view take. */
export function filterParams(values: LogFilterValues, scope: LogScope): Record<string, string> {
  const p: Record<string, string> = {};
  if (scope.deviceId) p.devices = scope.deviceId;
  else if (scope.groupDevices) p.devices = scope.groupDevices.join(",");
  else if (scope.siteId) p.sites = scope.siteId;
  else if (scope.organizationId) p.organizations = scope.organizationId;
  if (values.os) p.os = values.os;
  if (values.app) p.apps = values.app;
  if (values.source) p.sources = values.source;
  if (values.level) p.levels = values.level;
  return p;
}

/** The sources and applications that have logs in what the person may read: what the filters offer. */
export function useFacets() {
  // A week back, rounded to the hour so that the request is the same for a while.
  const since = useMemo(() => new Date(Math.floor(Date.now() / 3_600_000) * 3_600_000 - 7 * 24 * 3_600_000).toISOString(), []);
  const q = useApi<LogOverview>("/logs/overview", { facets: 1, since }, { staleTime: 5 * 60_000 });
  const sources = useMemo(() => {
    const have = new Set(q.data?.sources.map((s) => s.source) ?? []);
    return [...new Set([...SYSTEM_SOURCES, ...have])].sort();
  }, [q.data]);
  return { apps: q.data?.apps.map((a) => a.app).sort() ?? [], sources };
}

/** "nginx" or "windows.iis.access" as the console says it. */
export function appLabel(app: string): string {
  return app.charAt(0).toUpperCase() + app.slice(1);
}

/**
 * The filters every view shares: organization and site (the tree sets them too), time, operating system,
 * application, source and severity. Search, Live, Overview and Applications all read the same ones from the URL.
 */
export function FilterBar({ facets, hideSpan = false, children }: { facets: { apps: string[]; sources: string[] }; hideSpan?: boolean; children?: React.ReactNode }) {
  const { values, scope, url, set } = useLogFilters();
  const ids = { span: useId(), os: useId(), app: useId(), source: useId(), level: useId() };
  return (
    <Toolbar>
      {!hideSpan && (
        <Field label="Time" htmlFor={ids.span} className="min-w-40">
          <Select id={ids.span} value={values.span} onChange={(e) => set({ span: e.target.value })}>
            {COLLECTED_SPANS.map((s) => (
              <option key={s.value} value={s.value}>
                {s.label}
              </option>
            ))}
          </Select>
        </Field>
      )}
      <OrganizationSelect value={scope.organizationId} onChange={(v) => url.set({ organizationId: v, siteId: null, groupId: null, deviceId: null })} />
      <SiteSelect organizationId={scope.organizationId} value={scope.siteId} onChange={(v) => url.set({ siteId: v, groupId: null, deviceId: null })} />
      <Field label="Operating system" htmlFor={ids.os} className="min-w-36">
        <Select id={ids.os} value={values.os} onChange={(e) => set({ os: e.target.value })}>
          <option value="">Any</option>
          <option value="windows">Windows</option>
          <option value="linux">Linux</option>
        </Select>
      </Field>
      <Field label="Application" htmlFor={ids.app} className="min-w-40">
        <Select id={ids.app} value={values.app} onChange={(e) => set({ app: e.target.value })}>
          <option value="">Any</option>
          {facets.apps.map((a) => (
            <option key={a} value={a}>
              {appLabel(a)}
            </option>
          ))}
          {values.app && !facets.apps.includes(values.app) && <option value={values.app}>{appLabel(values.app)}</option>}
        </Select>
      </Field>
      <Field label="Source" htmlFor={ids.source} className="min-w-44">
        <Select id={ids.source} value={values.source} onChange={(e) => set({ source: e.target.value })}>
          <option value="">All sources</option>
          {facets.sources.map((s) => (
            <option key={s} value={s}>
              {collectedSourceName(s)}
            </option>
          ))}
        </Select>
      </Field>
      <Field label="Severity" htmlFor={ids.level} className="min-w-36">
        <Select id={ids.level} value={values.level} onChange={(e) => set({ level: e.target.value })}>
          {LEVELS.map(([v, l]) => (
            <option key={v} value={v}>
              {l}
            </option>
          ))}
        </Select>
      </Field>
      {children}
    </Toolbar>
  );
}
