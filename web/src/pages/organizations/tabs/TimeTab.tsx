import { useEffect, useRef, useState } from "react";
import { Link } from "react-router";
import { api } from "../../../api/client";
import { useApi, useApiMutation, useList } from "../../../api/hooks";
import type { NtpBulkResult, NtpFleet, NtpFleetDevice, NtpPolicy, NtpScope, NtpStatusKey } from "../../../api/ntp";
import type { AlertPolicy, DeviceGroupDetail, Organization, Site } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { useToast } from "../../../components/Toast";
import { Badge, Button, Card, EmptyState, ErrorState, InlineError, Segmented, Spinner, StatTile, TableWrap } from "../../../components/ui";
import { formatDateTime, formatRelative } from "../../../lib/format";
import { NtpPolicyDialog, type PolicyTarget } from "../../time/NtpPolicyDialog";
import { bulkText, offsetText, SCOPE_NAME, skewText, STATUS, verdictText } from "../../time/timeText";
import type { LevelTabProps } from "../levelTabs";

type Filter = "all" | "attention" | "refused";

/** A report older than this is read again when the tab opens. */
const STALE_MS = 10 * 60_000;

const ATTENTION: NtpStatusKey[] = ["drift", "blocked", "failing"];
const needsAttention = (d: NtpFleetDevice) => ATTENTION.includes(d.verdict.status);

/** Which organization, and which scope a policy made here covers. */
function useTarget(level: LevelTabProps["level"], id: string): { organizationId: string | null; siteId: string | null; target: PolicyTarget | null } {
  const org = useApi<Organization>(level === "organization" ? `/organizations/${id}` : null);
  const site = useApi<Site>(level === "site" ? `/sites/${id}` : null);
  const group = useApi<DeviceGroupDetail>(level === "group" ? `/device-groups/${id}` : null);
  if (level === "organization") return { organizationId: id, siteId: null, target: org.data ? { scope: "organization", targetId: id, name: org.data.name } : null };
  if (level === "site") return { organizationId: site.data?.organizationId ?? null, siteId: id, target: site.data ? { scope: "site", targetId: id, name: site.data.name } : null };
  return { organizationId: group.data?.organizationId ?? null, siteId: group.data?.siteId ?? null, target: group.data ? { scope: "group", targetId: id, name: group.data.name } : null };
}

/**
 * The Time tab of an organization, a site or a group (ADR-0086, amendment 1): the time policy set at this level, each
 * computer's time state against the policy that covers it, and the alerts for a clock that drifts. It reads the computers
 * by itself when it opens (no read button). A computer's own
 * Time tab has the detail. The server shows only the computers the viewer can see.
 */
export function TimeTab({ level, id }: LevelTabProps) {
  const toast = useToast();
  const { canAt } = useAuth();
  const [filter, setFilter] = useState<Filter>("all");
  const [dialog, setDialog] = useState(false);
  const { organizationId, siteId, target } = useTarget(level, id);
  const param = level === "organization" ? "organizationId" : level === "site" ? "siteId" : "groupId";
  const fleet = useApi<NtpFleet>("/ntp/fleet", { [param]: id }, { refetchInterval: 30_000 });
  const policies = useList<NtpPolicy>(organizationId ? "/ntp/policies" : null, { organizationId: organizationId ?? undefined });
  const configure = organizationId !== null && canAt("device.configure", { organizationId, siteId: siteId ?? undefined });
  const bulk = { [param]: id };
  const apply = useApiMutation(() => api.post<NtpBulkResult>("/ntp/apply", bulk), {
    invalidate: ["/ntp"],
    onSuccess: (r) => toast.success(bulkText("Started setting the time", r)),
  });
  // What the tab shows is read by itself: when it opens and a computer has no report, or an old one, every computer is asked
  // once (the server leaves alone the ones read in the last two minutes). The table follows as the reports come in.
  const read = useApiMutation(() => api.post<NtpBulkResult>("/ntp/read", bulk), { invalidate: ["/ntp"] });
  const asked = useRef(false);
  const devices = fleet.data?.devices;
  useEffect(() => {
    if (!devices || asked.current) return;
    const stale = devices.some((d) => d.online && (!d.state.known || !d.state.takenAt || Date.now() - new Date(d.state.takenAt).getTime() > STALE_MS));
    if (!stale) return;
    asked.current = true;
    read.mutate();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [devices]);

  if (fleet.isPending) return <Spinner />;
  if (fleet.isError) return <ErrorState error={fleet.error} onRetry={() => void fleet.refetch()} />;
  const f = fleet.data;
  const here = target ? (policies.items.find((p) => p.scope === target.scope && targetIs(p, target)) ?? null) : null;
  const refused = f.devices.filter((d) => skewText(d) !== null).length;
  const shown = f.devices.filter((d) => (filter === "attention" ? needsAttention(d) : filter === "refused" ? skewText(d) !== null : true));
  const inStep = f.counts.compliant ?? 0;

  return (
    <div className="flex flex-col gap-5">
      <div className="grid grid-cols-2 gap-3 lg:grid-cols-4">
        <StatTile label="Computers" value={f.devices.length} hint={f.truncated ? "The first 500" : undefined} />
        <StatTile label="In step with a policy" value={inStep} />
        <StatTile label="Need attention" value={f.devices.filter(needsAttention).length} />
        <StatTile label="Clock refused by the server" value={refused} hint={refused > 0 ? "These cannot check in until the clock is right" : undefined} />
      </div>

      <Card
        title="Time policy"
        actions={
          <div className="flex gap-2">
            {configure && (
              <Button size="sm" onClick={() => setDialog(true)} disabled={!target}>
                {here ? "Edit policy" : "Add a policy"}
              </Button>
            )}
          </div>
        }
      >
        {here ? <PolicySummary policy={here} /> : <p className="text-sm text-muted">No policy is set for this {level}. {inheritedNote(f)}</p>}
        <InlineError error={apply.error} />
        {configure && (
          <div className="mt-3">
            <Button size="sm" loading={apply.isPending} onClick={() => apply.mutate()} disabled={f.devices.length === 0}>
              Apply now
            </Button>
          </div>
        )}
      </Card>

      {organizationId && (level === "organization" || level === "site") && <ClockAlerts organizationId={organizationId} siteId={siteId} canEdit={configure} />}

      {f.devices.length === 0 ? (
        <Card>
          <EmptyState title="No computers here">Time management covers Windows and Linux computers with the EasyRMM agent. None are in this {level}.</EmptyState>
        </Card>
      ) : (
        <Card
          title="Computers"
          padded={false}
          actions={
            <Segmented
              label="Show"
              value={filter}
              onChange={setFilter}
              options={[
                { value: "all", label: "All" },
                { value: "attention", label: "Needs attention" },
                { value: "refused", label: "Clock refused" },
              ]}
            />
          }
        >
          <TableWrap className="rounded-none border-0">
            <table className="w-full text-left text-sm" aria-label="Computers and their time">
              <thead>
                <tr className="text-xs text-muted">
                  <th className="px-4 py-2 font-medium">Computer</th>
                  <th className="px-2 py-2 font-medium">Policy</th>
                  <th className="px-2 py-2 font-medium">State</th>
                  <th className="px-2 py-2 font-medium">Time zone</th>
                  <th className="px-2 py-2 font-medium">Time source</th>
                  <th className="px-2 py-2 text-right font-medium">Off by</th>
                  <th className="px-2 py-2 font-medium">Read</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-line">
                {shown.map((d) => (
                  <ComputerRow key={d.id} d={d} />
                ))}
              </tbody>
            </table>
          </TableWrap>
        </Card>
      )}
      {target && <NtpPolicyDialog open={dialog} onClose={() => setDialog(false)} target={target} policy={here} />}
    </div>
  );
}

function targetIs(p: NtpPolicy, t: PolicyTarget): boolean {
  const own = { organization: p.organizationId, site: p.siteId, group: p.groupId, device: p.deviceId } as Record<NtpScope, string | null>;
  return own[t.scope] === t.targetId;
}

function inheritedNote(f: NtpFleet): string {
  const covered = f.devices.filter((d) => d.policy !== "").length;
  return covered > 0 ? `${covered} of its computers are covered by a policy set at another level.` : "";
}

function PolicySummary({ policy }: { policy: NtpPolicy }) {
  const rows: [string, string][] = [
    ["Time servers", policy.ntpServers || "Not managed"],
    ["Windows time zone", policy.windowsTimezone || "Not managed"],
    ["Linux time zone", policy.linuxTimezone || "Not managed"],
  ];
  return (
    <dl className="grid gap-x-6 gap-y-1.5 text-sm sm:grid-cols-[max-content_1fr]">
      {rows.map(([k, v]) => (
        <div key={k} className="contents">
          <dt className="text-muted">{k}</dt>
          <dd className="break-words">{v}</dd>
        </div>
      ))}
      <dt className="text-muted">Domain computers</dt>
      <dd>{policy.allowDomain ? "The time servers are set on them too" : "Their time servers are left alone"}</dd>
      <dt className="text-muted">Status</dt>
      <dd>{policy.enabled ? <Badge tone="ok">On</Badge> : <Badge tone="neutral">Off</Badge>}</dd>
    </dl>
  );
}

function ComputerRow({ d }: { d: NtpFleetDevice }) {
  const s = STATUS[d.verdict.status];
  const skew = skewText(d);
  const st = d.state;
  const servers = st.known ? (st.servers ?? []).join(" ") : "";
  return (
    <tr>
      <td className="px-4 py-2">
        <Link to={`/devices/${d.id}?tab=ntp`} className="font-medium text-accent hover:underline">
          {d.name}
        </Link>
        <div className="text-xs text-muted">
          {[d.siteName, d.groupName, d.platform === "windows" ? "Windows" : "Linux"].filter(Boolean).join(" · ")}
          {!d.online && " · offline"}
        </div>
        {skew && <div className="text-xs text-danger">{skew}</div>}
      </td>
      <td className="px-2 py-2 text-muted">{d.policy ? SCOPE_NAME[d.policy] : "None"}</td>
      <td className="px-2 py-2">
        <Badge tone={s.tone} title={verdictText(d.verdict, d.attempts)}>
          {s.label}
        </Badge>
        {d.note && d.verdict.status !== "compliant" && <div className="max-w-56 truncate text-xs text-muted" title={d.note}>{d.note}</div>}
      </td>
      <td className="px-2 py-2">{st.known ? st.timezone || "—" : "—"}</td>
      <td className="px-2 py-2">
        <div className="max-w-56 truncate" title={servers || st.source}>{st.known ? servers || st.source || "—" : "—"}</div>
        {st.known && st.synchronized === false && <div className="text-xs text-warn">Not synchronized</div>}
        {st.known && st.guarded && <div className="text-xs text-muted">{st.domain}</div>}
      </td>
      <td className="px-2 py-2 text-right tabular-nums">{st.known ? offsetText(st.offsetMs) : "—"}</td>
      <td className="px-2 py-2 text-muted">{st.takenAt ? <span title={formatDateTime(st.takenAt)}>{formatRelative(st.takenAt)}</span> : "Never"}</td>
    </tr>
  );
}

const CLOCK_KINDS = [
  { kind: "ntp_clock_drift" as const, name: "Clock drift", what: "The clock is off by 10 seconds or more", threshold: 10, minutes: 1 },
  { kind: "ntp_not_synced" as const, name: "Clock not synchronized", what: "The time service follows no source for 30 minutes", threshold: null, minutes: 30 },
];

/** Alert policies for the clock, made with the same alert-policy API as every other alert (notifications follow it). */
function ClockAlerts({ organizationId, siteId, canEdit }: { organizationId: string; siteId: string | null; canEdit: boolean }) {
  const toast = useToast();
  const list = useList<AlertPolicy>("/alert-policies", { organizationId, ...(siteId ? { siteId } : {}) });
  const make = useApiMutation(
    (k: (typeof CLOCK_KINDS)[number]) =>
      api.post<AlertPolicy>("/alert-policies", {
        organizationId,
        ...(siteId ? { siteId } : {}),
        name: k.name,
        description: k.what,
        kind: k.kind,
        threshold: k.threshold,
        minutes: k.minutes,
        severity: "warning",
        enabled: true,
      }),
    { invalidate: ["/alert-policies", "/alerts", "/audit"], onSuccess: (p) => toast.success(`Added the alert policy ${p.name}.`) },
  );
  const mine = (kind: string) => list.items.find((p) => (p.kind as string) === kind && p.organizationId === organizationId && (p.siteId ?? null) === siteId);
  return (
    <Card title="Clock alerts">
      <p className="mb-3 text-sm text-muted">
        A computer the server refuses for a wrong clock always raises “Clock is wrong”, which says how far off it is. These two policies catch a clock that is drifting or not
        following a source before it gets that far. Where they notify is set in Notifications.
      </p>
      <ul className="flex flex-col divide-y divide-line">
        {CLOCK_KINDS.map((k) => {
          const p = mine(k.kind);
          return (
            <li key={k.kind} className="flex items-center justify-between gap-3 py-2 text-sm">
              <div>
                <div className="font-medium">{k.name}</div>
                <div className="text-muted">{k.what}</div>
              </div>
              {p ? (
                <Badge tone={p.enabled ? "ok" : "neutral"}>{p.enabled ? "Watching" : "Off"}</Badge>
              ) : (
                canEdit && (
                  <Button size="sm" loading={make.isPending && make.variables?.kind === k.kind} onClick={() => make.mutate(k)}>
                    Add the alert
                  </Button>
                )
              )}
            </li>
          );
        })}
      </ul>
      <InlineError error={make.error} />
    </Card>
  );
}
