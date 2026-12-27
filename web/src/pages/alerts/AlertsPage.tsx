import { useEffect, useId, useMemo, useRef, type ReactNode, type Ref } from "react";
import { Link, Navigate } from "react-router";
import { BellRing, CheckCircle2, OctagonAlert } from "lucide-react";
import { useApi, useDeviceAlertCounts, useList } from "../../api/hooks";
import type { AlertEntry, Device, DeviceGroup } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { DeviceScope, GroupSelect, OrganizationSelect, SiteSelect } from "../../components/Filters";
import { Badge, Button, cx, EmptyState, ErrorState, Field, PageHeader, Select, Spinner, TableWrap, Toolbar } from "../../components/ui";
import { formatDateTime, formatDuration, formatRelative, plural } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { AlertActions, useAlertAction } from "./AlertActions";
import { AlertLink } from "./alertLink";
import { AlertFlashToggle, conditionText, DiskSubject, policyScope, resolutionText, risingHint, SeverityBadge, valueText } from "./alertText";

/** The policies of an alert scope (ADR-0072): a site's or organization's own page, a group's or device's site, otherwise Settings. */
function usePoliciesHref(): string {
  const url = useUrlState();
  const siteParam = url.get("siteId");
  const groupId = url.get("groupId");
  const deviceId = url.get("deviceId");
  const group = useApi<DeviceGroup>(!siteParam && groupId ? `/device-groups/${groupId}` : null);
  const device = useApi<Device>(!siteParam && !groupId && deviceId ? `/devices/${deviceId}` : null);
  const siteId = siteParam || group.data?.siteId || device.data?.siteId;
  const organizationId = url.get("organizationId");
  if (siteId) return `/sites/${siteId}?tab=alert-policies`;
  if (organizationId) return `/organizations/${organizationId}?tab=alert-policies`;
  return "/settings?tab=alert-policies";
}

export function AlertsPage() {
  const url = useUrlState();
  const { can } = useAuth();
  const policiesHref = usePoliciesHref();
  // The old Policies tab: `/alerts?tab=policies[&organizationId=]` goes to the policies of its scope.
  if (url.get("tab") === "policies") {
    const id = url.get("organizationId");
    return <Navigate to={id ? `/organizations/${id}?tab=alert-policies` : "/settings?tab=alert-policies"} replace />;
  }

  return (
    <>
      <PageHeader
        title="Alerts"
        subtitle="What needs attention on the devices you support. Policies are checked every minute."
        actions={
          <>
            {can("monitoring.view") && (
              <Link to={policiesHref} className="text-sm font-medium text-accent hover:underline">
                Policies
              </Link>
            )}
            <AlertFlashToggle />
          </>
        }
      />
      <AlertList policiesHref={policiesHref} />
    </>
  );
}

function AlertList({ policiesHref }: { policiesHref: string }) {
  const url = useUrlState();
  const severityId = useId();
  const organizationId = url.get("organizationId");
  const siteId = url.get("siteId");
  const groupId = url.get("groupId");
  const severity = url.get("severity");
  const deviceId = url.get("deviceId");
  const filters = {
    organizationId: organizationId || undefined,
    siteId: siteId || undefined,
    groupId: groupId || undefined,
    severity: severity || undefined,
    deviceId: deviceId || undefined,
  };
  const live = useAlertPage("active", "before", filters);
  const history = useAlertPage("resolved", "resolvedBefore", filters);
  const filtered = Boolean(organizationId || siteId || groupId || severity || deviceId);
  // Both sections page from the start again when a filter changes.
  const filter = (patch: Record<string, string | null>) => url.set({ ...patch, before: null, resolvedBefore: null });
  const clear = () => filter({ organizationId: null, siteId: null, groupId: null, severity: null, deviceId: null });

  // Links from before the page had two sections (?status=resolved) land on the history, once the live list above it
  // has its height.
  const historyRef = useRef<HTMLElement>(null);
  // Whether each device has an active critical alert, whatever this page shows: one request for every row, shared
  // with the menu's alerts tree.
  const counts = useDeviceAlertCounts(true);
  const critical = useMemo(() => new Set(counts.items.filter((c) => c.critical > 0).map((c) => c.deviceId)), [counts.items]);
  const toHistory = url.get("status") === "resolved";
  const ready = !live.list.isPending && !history.list.isPending;
  useEffect(() => {
    if (toHistory && ready) historyRef.current?.scrollIntoView?.();
  }, [toHistory, ready]);

  return (
    <>
      <Toolbar>
        <OrganizationSelect value={organizationId} onChange={(v) => filter({ organizationId: v, siteId: null, groupId: null, deviceId: null })} />
        <SiteSelect organizationId={organizationId} value={siteId} onChange={(v) => filter({ siteId: v, groupId: null, deviceId: null })} />
        <GroupSelect siteId={siteId} value={groupId} onChange={(v) => filter({ groupId: v, deviceId: null })} />
        <Field label="Severity" htmlFor={severityId} className="min-w-36">
          <Select id={severityId} value={severity} onChange={(e) => filter({ severity: e.target.value })}>
            <option value="">All severities</option>
            <option value="critical">Critical</option>
            <option value="warning">Warning</option>
          </Select>
        </Field>
        {deviceId && <DeviceScope deviceId={deviceId} clearLabel="Show alerts on every device" onClear={() => filter({ deviceId: null })} />}
      </Toolbar>

      <AlertSection title="Live" note="Open and acknowledged alerts.">
        <Listed
          page={live}
          filtered={filtered}
          onClear={clear}
          noMatch="No active alerts match these filters"
          none={<NoneActive policiesHref={policiesHref} />}
        >
          <LiveTable alerts={live.list.items} critical={critical} />
        </Listed>
      </AlertSection>

      <AlertSection ref={historyRef} title="History" note="Resolved alerts. The log keeps every alert.">
        <Listed
          page={history}
          filtered={filtered}
          onClear={clear}
          noMatch="No resolved alerts match these filters"
          none={
            <EmptyState title="No resolved alerts" icon={<BellRing className="size-8" aria-hidden />}>
              Alerts that clear on their own or are resolved by hand are listed here.
            </EmptyState>
          }
        >
          <HistoryTable alerts={history.list.items} />
        </Listed>
      </AlertSection>
    </>
  );
}

/** One section's page of the alert list; its cursor is in the URL under `param`. */
function useAlertPage(status: "active" | "resolved", param: string, filters: Record<string, string | undefined>) {
  const url = useUrlState();
  const before = url.get(param);
  const list = useList<AlertEntry>("/alerts", { status, ...filters, before: before || undefined, limit: 100 }, { keepPrevious: true, refetchInterval: 30_000 });
  return { list, before, toNewest: () => url.set({ [param]: null }), toOlder: () => url.set({ [param]: list.next }) };
}

function AlertSection({ ref, title, note, children }: { ref?: Ref<HTMLElement>; title: string; note: string; children: ReactNode }) {
  const id = useId();
  return (
    <section ref={ref} aria-labelledby={id} className="mb-8">
      <h2 id={id} className="text-base font-semibold">
        {title}
      </h2>
      <p className="mb-2 text-xs text-muted">{note}</p>
      {children}
    </section>
  );
}

/** A section's table with its paging, or what there is instead: loading, the error, or why it is empty. */
function Listed({
  page: { list, before, toNewest, toOlder },
  filtered,
  onClear,
  noMatch,
  none,
  children,
}: {
  page: ReturnType<typeof useAlertPage>;
  filtered: boolean;
  onClear: () => void;
  noMatch: string;
  none: ReactNode;
  children: ReactNode;
}) {
  if (list.isPending) return <Spinner />;
  if (list.isError) return <ErrorState error={list.error} onRetry={() => void list.refetch()} />;
  const newest = before && (
    <Button size="sm" variant="ghost" onClick={toNewest}>
      Newest
    </Button>
  );
  if (list.items.length === 0) {
    return (
      <>
        {filtered ? <EmptyState title={noMatch} action={<Button onClick={onClear}>Clear filters</Button>} /> : none}
        {newest}
      </>
    );
  }
  return (
    <>
      {children}
      <div className="mt-2 flex flex-wrap items-center justify-between gap-2 text-xs text-muted">
        <span>
          {plural(list.items.length, "alert")}
          {before ? ", older page" : ", newest first"}
        </span>
        <span className="flex gap-1">
          {newest}
          {list.next && (
            <Button size="sm" variant="ghost" onClick={toOlder}>
              Older
            </Button>
          )}
        </span>
      </div>
    </>
  );
}

function NoneActive({ policiesHref }: { policiesHref: string }) {
  const { can } = useAuth();
  return (
    <EmptyState
      title="No active alerts"
      icon={<CheckCircle2 className="size-8 text-ok" aria-hidden />}
      action={can("monitoring.view") ? <Link to={policiesHref} className="text-sm font-medium text-accent hover:underline">Review policies</Link> : undefined}
    >
      Every device you support is within its alert policies.
    </EmptyState>
  );
}

function LiveTable({ alerts, critical }: { alerts: AlertEntry[]; critical: ReadonlySet<string> }) {
  const actions = useAlertAction();
  const anyActions = alerts.some((a) => a.canManage);
  return (
    <TableWrap>
      <table className="table-base">
        <thead>
          <tr>
            <th className="hidden w-px sm:table-cell">Severity</th>
            <th>Alert</th>
            <th>Device</th>
            <th className="hidden md:table-cell">Latest</th>
            <th className="hidden lg:table-cell">Opened</th>
            <th className="hidden sm:table-cell">Status</th>
            {anyActions && (
              <th className="hidden sm:table-cell">
                <span className="sr-only">Actions</span>
              </th>
            )}
          </tr>
        </thead>
        <tbody>
          {alerts.map((a) => (
            <tr key={a.id}>
              <td className="hidden sm:table-cell">
                <SeverityBadge severity={a.severity} />
              </td>
              <AlertCell alert={a}>
                {a.canManage && risingHint(a) && <p className="mt-0.5 max-w-md text-xs text-muted">{risingHint(a)}</p>}
                <p className="mt-0.5 text-xs text-muted sm:hidden">
                  <StatusText alert={a} />
                </p>
                <AlertActions alert={a} actions={actions} align="start" className="mt-2 sm:hidden" />
              </AlertCell>
              <DeviceCell alert={a} critical={a.deviceId !== null && critical.has(a.deviceId)} />
              <td className="hidden whitespace-nowrap tabular-nums md:table-cell">{valueText(a)}</td>
              <td className="hidden whitespace-nowrap text-muted lg:table-cell" title={formatDateTime(a.openedAt)}>
                {formatRelative(a.openedAt)}
              </td>
              <td className="hidden text-sm sm:table-cell">
                <StatusText alert={a} />
              </td>
              {anyActions && (
                <td className="hidden w-px sm:table-cell">
                  <AlertActions alert={a} actions={actions} nowrap />
                </td>
              )}
            </tr>
          ))}
        </tbody>
      </table>
    </TableWrap>
  );
}

function HistoryTable({ alerts }: { alerts: AlertEntry[] }) {
  return (
    <TableWrap>
      <table className="table-base">
        <thead>
          <tr>
            <th className="hidden w-px sm:table-cell">Severity</th>
            <th>Alert</th>
            <th>Device</th>
            <th className="hidden lg:table-cell">Opened</th>
            <th className="hidden md:table-cell">Resolved</th>
            <th className="hidden md:table-cell">Lasted</th>
            <th className="hidden sm:table-cell">How it resolved</th>
          </tr>
        </thead>
        <tbody>
          {alerts.map((a) => (
            <tr key={a.id}>
              <td className="hidden sm:table-cell">
                <SeverityBadge severity={a.severity} />
              </td>
              <AlertCell alert={a}>
                <p className="mt-0.5 text-xs text-muted sm:hidden">
                  {resolutionText(a)}, {formatRelative(a.resolvedAt)}
                </p>
              </AlertCell>
              <DeviceCell alert={a} critical={false} />
              <td className="hidden whitespace-nowrap text-muted lg:table-cell">{formatDateTime(a.openedAt)}</td>
              <td className="hidden whitespace-nowrap text-muted md:table-cell">{formatDateTime(a.resolvedAt)}</td>
              <td className="hidden whitespace-nowrap tabular-nums md:table-cell">
                {a.resolvedAt ? formatDuration((Date.parse(a.resolvedAt) - Date.parse(a.openedAt)) / 1000) : "—"}
              </td>
              <td className="hidden text-sm sm:table-cell">{resolutionText(a)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </TableWrap>
  );
}

/** The alert's name, linked to its details, and its condition; then what a section adds under them. */
function AlertCell({ alert: a, children }: { alert: AlertEntry; children: ReactNode }) {
  return (
    <td className="min-w-40">
      <div className="mb-1 sm:hidden">
        <SeverityBadge severity={a.severity} />
      </div>
      <AlertLink id={a.id} label={`${a.name} on ${a.deviceName}, details`} title="Show the alert's details" className="font-medium break-words hover:text-accent">
        {a.name}
      </AlertLink>
      <DiskSubject alert={a} />
      <p className="text-xs text-muted">{conditionText(a)}</p>
      {children}
    </td>
  );
}

function DeviceCell({ alert: a, critical }: { alert: AlertEntry; critical: boolean }) {
  return (
    <td className="min-w-32">
      <DeviceName alert={a} critical={critical} />
      <p className="text-xs break-words text-muted">
        {a.organizationName} / {a.siteName}
      </p>
    </td>
  );
}

/** The device's name, linked; it pulses in red, with the critical icon, while the device has an active critical alert. */
function DeviceName({ alert: a, critical }: { alert: AlertEntry; critical: boolean }) {
  if (a.deviceId === null) {
    // The device was removed, or moved to another organization: the alert keeps its name, with nothing to open.
    return (
      <>
        <span className="mr-1.5 font-medium break-words">{a.deviceName}</span>
        <Badge tone="neutral">Removed device</Badge>
      </>
    );
  }
  return (
    <Link
      to={`/devices/${a.deviceId}`}
      title={critical ? `${a.deviceName} has an active critical alert` : undefined}
      aria-label={critical ? `${a.deviceName}, active critical alert` : undefined}
      className={cx("font-medium break-words", critical ? "alert-active-pulse rounded-sm hover:underline" : "hover:text-accent")}
    >
      {critical && <OctagonAlert className="mr-1 inline size-3.5 align-[-2px]" aria-hidden />}
      {a.deviceName}
    </Link>
  );
}

/** Open, acknowledged by whom, or how it resolved and when. */
function StatusText({ alert: a }: { alert: AlertEntry }) {
  if (a.status === "open") return <span className="font-medium text-fg">Open</span>;
  if (a.status === "acknowledged") {
    return (
      <span title={a.acknowledgedAt ? formatDateTime(a.acknowledgedAt) : undefined}>
        Acknowledged{a.acknowledgedBy ? <span className="text-muted"> by {a.acknowledgedBy}</span> : null}
      </span>
    );
  }
  return (
    <span className="text-muted" title={a.resolvedAt ? formatDateTime(a.resolvedAt) : undefined}>
      {resolutionText(a)}, {formatRelative(a.resolvedAt)}
    </span>
  );
}
