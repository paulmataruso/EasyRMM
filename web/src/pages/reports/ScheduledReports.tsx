import { useState, type FormEvent } from "react";
import { CalendarClock, Pencil, Plus, Send, Trash2 } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApiMutation, useList, useOrganizations, useSites } from "../../api/hooks";
import type { ReportName, ScheduleKind, ScheduledReport, ScheduledReportInput, ScheduledReportParams, TaskSchedule } from "../../api/types";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, EmptyState, ErrorState, Field, IconButton, InlineError, Select, Spinner, TableWrap, TextField } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { BREAKDOWNS } from "./deviceCountFilters";
import { SUPPORT_FILTERS, WARRANTY_FILTERS } from "./lifecycleFilters";

/** The reports a schedule can run: the ones the caller can read. */
export interface ReportChoice {
  name: ReportName;
  label: string;
  filters: readonly string[];
}

const DAY_NAMES = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];

function describe(s: TaskSchedule, tz: string): string {
  const at = s.at ?? "";
  switch (s.kind) {
    case "weekly":
      return `${(s.days ?? []).map((d) => DAY_NAMES[d]).join(", ")} at ${at} (${tz})`;
    case "monthly":
      return `Day ${s.dayOfMonth} of each month at ${at} (${tz})`;
    case "once":
      return `Once, ${s.date} ${at} (${tz})`;
    case "interval":
      return `Every ${s.everyMinutes} minutes`;
    default:
      return `Every day at ${at} (${tz})`;
  }
}

export function ScheduledReports({ reports }: { reports: ReportChoice[] }) {
  const toast = useToast();
  const list = useList<ScheduledReport>("/reports/schedules", undefined, { keepPrevious: true });
  const [editing, setEditing] = useState<ScheduledReport | "new" | null>(null);
  const [deleting, setDeleting] = useState<ScheduledReport | null>(null);

  const toggle = useApiMutation(
    (r: ScheduledReport) => api.put<ScheduledReport>(`/reports/schedules/${r.id}`, toInput(r, { enabled: !r.enabled })),
    { invalidate: ["/reports/schedules"] },
  );
  const runNow = useApiMutation((r: ScheduledReport) => api.post<ScheduledReport>(`/reports/schedules/${r.id}/run`), {
    invalidate: ["/reports/schedules"],
    onSuccess: (r) => toast.success(`Sent ${r.name} to ${r.recipients.join(", ")}.`),
  });
  const remove = useApiMutation((r: ScheduledReport) => api.del(`/reports/schedules/${r.id}`), {
    invalidate: ["/reports/schedules"],
    onSuccess: () => setDeleting(null),
  });

  const newButton = (
    <Button variant="primary" onClick={() => setEditing("new")}>
      <Plus className="size-4" aria-hidden />
      New scheduled report
    </Button>
  );

  return (
    <>
      <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
        <p className="max-w-3xl text-sm text-muted">
          Email a report on a schedule, as a CSV file or a table in the message. It runs with your permissions, checked again each time, in the time zone
          of its site or organization.
        </p>
        {newButton}
      </div>
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : list.items.length === 0 ? (
        <EmptyState title="No scheduled reports" icon={<CalendarClock className="size-8" aria-hidden />} action={newButton}>
          Pick a report, a schedule and who gets it.
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th>Name</th>
                <th className="hidden md:table-cell">Where</th>
                <th>Schedule</th>
                <th>Next</th>
                <th>Last</th>
                <th className="w-0">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {list.items.map((r) => (
                <tr key={r.id}>
                  <td>
                    <div className="font-medium text-fg">{r.name}</div>
                    <div className="text-xs text-muted">
                      {reports.find((c) => c.name === r.reportName)?.label ?? r.reportName} · {r.format.toUpperCase()} · {r.recipients.join(", ")}
                    </div>
                  </td>
                  <td className="hidden md:table-cell">{r.siteName ? `${r.organizationName} / ${r.siteName}` : r.organizationName}</td>
                  <td className="text-sm">{describe(r.schedule, r.timezone)}</td>
                  <td title={formatDateTime(r.nextRunAt)}>{r.enabled && r.nextRunAt ? formatRelative(r.nextRunAt) : <Badge>Off</Badge>}</td>
                  <td>
                    {r.lastStatus === "" ? (
                      "—"
                    ) : (
                      <span title={r.lastDetail}>
                        <Badge tone={r.lastStatus === "sent" ? "ok" : "danger"}>{r.lastStatus}</Badge> {r.lastRunAt ? formatRelative(r.lastRunAt) : ""}
                      </span>
                    )}
                  </td>
                  <td>
                    <div className="flex items-center gap-1">
                      <label className="flex items-center gap-1 text-xs text-muted">
                        <input
                          type="checkbox"
                          className="size-4 accent-accent"
                          checked={r.enabled}
                          disabled={toggle.isPending}
                          onChange={() => toggle.mutate(r)}
                          aria-label={`Enabled: ${r.name}`}
                        />
                        On
                      </label>
                      <IconButton label={`Send ${r.name} now`} disabled={runNow.isPending} onClick={() => runNow.mutate(r)}>
                        <Send className="size-4" aria-hidden />
                      </IconButton>
                      <IconButton label={`Edit ${r.name}`} onClick={() => setEditing(r)}>
                        <Pencil className="size-4" aria-hidden />
                      </IconButton>
                      <IconButton label={`Delete ${r.name}`} onClick={() => setDeleting(r)}>
                        <Trash2 className="size-4" aria-hidden />
                      </IconButton>
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {toggle.isError && <InlineError error={toggle.error} />}
      {runNow.isError && <InlineError error={runNow.error} />}
      {editing && <ScheduleDialog report={editing === "new" ? null : editing} reports={reports} onClose={() => setEditing(null)} />}
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && remove.mutate(deleting)}
        title="Delete scheduled report?"
        confirmLabel="Delete"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        {deleting?.name} will no longer be sent. The report itself is not affected.
      </ConfirmDialog>
    </>
  );
}

function toInput(r: ScheduledReport, over: Partial<ScheduledReportInput> = {}): ScheduledReportInput {
  return {
    organizationId: r.organizationId,
    siteId: r.siteId,
    name: r.name,
    reportName: r.reportName,
    params: r.params,
    schedule: r.schedule,
    recipients: r.recipients,
    format: r.format,
    enabled: r.enabled,
    ...over,
  };
}

function ScheduleDialog({ report, reports, onClose }: { report: ScheduledReport | null; reports: ReportChoice[]; onClose: () => void }) {
  const toast = useToast();
  const orgs = useOrganizations();
  const [name, setName] = useState(report?.name ?? "");
  const [organizationId, setOrganizationId] = useState(report?.organizationId ?? "");
  const [siteId, setSiteId] = useState(report?.siteId ?? "");
  const [reportName, setReportName] = useState<ReportName | "">(report?.reportName ?? reports[0]?.name ?? "");
  const [params, setParams] = useState<ScheduledReportParams>(report?.params ?? {});
  const [recipients, setRecipients] = useState((report?.recipients ?? []).join(", "));
  const [format, setFormat] = useState<"csv" | "html">(report?.format ?? "csv");
  const [kind, setKind] = useState<ScheduleKind>(report?.schedule.kind ?? "weekly");
  const [at, setAt] = useState(report?.schedule.at?.slice(0, 5) ?? "06:00");
  const [days, setDays] = useState<number[]>(report?.schedule.days ?? [1]);
  const [dayOfMonth, setDayOfMonth] = useState(report?.schedule.dayOfMonth ?? 1);
  const [enabled, setEnabled] = useState(report?.enabled ?? true);
  const sites = useSites(organizationId || null);
  const filters = reports.find((c) => c.name === reportName)?.filters ?? [];
  const setParam = <K extends keyof ScheduledReportParams>(key: K, value: ScheduledReportParams[K]) =>
    setParams((p) => ({ ...p, [key]: value === "" ? undefined : value }));
  const num = (v: string) => (v === "" ? undefined : Number(v));

  const save = useApiMutation(
    (input: ScheduledReportInput) => (report ? api.put<ScheduledReport>(`/reports/schedules/${report.id}`, input) : api.post<ScheduledReport>("/reports/schedules", input)),
    {
      invalidate: ["/reports/schedules"],
      onSuccess: (r) => {
        toast.success(`Saved ${r.name}.`);
        onClose();
      },
    },
  );

  function submit(e: FormEvent) {
    e.preventDefault();
    if (reportName === "") return;
    const schedule: TaskSchedule = { kind, at };
    if (kind === "weekly") schedule.days = days;
    if (kind === "monthly") schedule.dayOfMonth = dayOfMonth;
    // Only the filters this report has go with it.
    const keep: ScheduledReportParams = {};
    if (filters.includes("platform")) keep.platform = params.platform;
    if (filters.includes("search")) keep.q = params.q;
    if (filters.includes("health")) Object.assign(keep, { offlineDays: params.offlineDays, diskPercent: params.diskPercent });
    if (filters.includes("alerts")) Object.assign(keep, { days: params.days, severity: params.severity });
    if (filters.includes("installations")) keep.days = params.days;
    if (filters.includes("compliance")) keep.compliance = params.compliance;
    if (filters.includes("posture")) keep.posture = params.posture;
    if (filters.includes("lifecycle")) Object.assign(keep, { warranty: params.warranty, support: params.support });
    if (filters.includes("devicecounts")) keep.breakdown = params.breakdown;
    save.mutate({
      organizationId,
      siteId: siteId || null,
      name,
      reportName,
      params: keep,
      schedule,
      recipients: recipients.split(/[\s,;]+/).filter((a) => a !== ""),
      format,
      enabled,
    });
  }

  return (
    <Dialog open onClose={onClose} title={report ? `Edit ${report.name}` : "New scheduled report"} size="lg">
      <form onSubmit={submit} className="flex flex-col gap-4">
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} required maxLength={200} error={fieldError(save.error, "name")} />
        {!report && (
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label="Organization" htmlFor="sr-org" required>
              <Select
                id="sr-org"
                value={organizationId}
                onChange={(e) => {
                  setOrganizationId(e.target.value);
                  setSiteId("");
                }}
                required
              >
                <option value="">Choose…</option>
                {orgs.items.map((o) => (
                  <option key={o.id} value={o.id}>
                    {o.name}
                  </option>
                ))}
              </Select>
            </Field>
            <Field label="Site" htmlFor="sr-site" hint="Leave empty for every site.">
              <Select id="sr-site" value={siteId} onChange={(e) => setSiteId(e.target.value)} disabled={!organizationId}>
                <option value="">Every site</option>
                {sites.items.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.name}
                  </option>
                ))}
              </Select>
            </Field>
          </div>
        )}
        <Field label="Report" htmlFor="sr-report" required error={fieldError(save.error, "reportName")}>
          <Select id="sr-report" value={reportName} onChange={(e) => {
              const chosen = e.target.value as ReportName;
              setReportName(chosen);
              // A month's counts are sent once, after the month has ended.
              if (!report && chosen === "device-counts") {
                setKind("monthly");
                setDayOfMonth(2);
              }
            }}
            required
          >
            {reports.map((c) => (
              <option key={c.name} value={c.name}>
                {c.label}
              </option>
            ))}
          </Select>
        </Field>
        <div className="grid gap-4 sm:grid-cols-2">
          {filters.includes("platform") && (
            <Field label="Platform" htmlFor="sr-platform">
              <Select id="sr-platform" value={params.platform ?? ""} onChange={(e) => setParam("platform", e.target.value)}>
                <option value="">All platforms</option>
                <option value="windows">Windows</option>
                <option value="linux">Linux</option>
              </Select>
            </Field>
          )}
          {filters.includes("search") && <TextField label="Search" value={params.q ?? ""} onChange={(e) => setParam("q", e.target.value)} maxLength={200} />}
          {(filters.includes("alerts") || filters.includes("installations")) && (
            <Field label="Period" htmlFor="sr-days">
              <Select id="sr-days" value={String(params.days ?? "")} onChange={(e) => setParam("days", num(e.target.value))}>
                <option value="7">The last 7 days</option>
                <option value="">The last 30 days</option>
                <option value="90">The last 90 days</option>
                <option value="365">The last year</option>
              </Select>
            </Field>
          )}
          {filters.includes("alerts") && (
            <Field label="Severity" htmlFor="sr-severity">
              <Select id="sr-severity" value={params.severity ?? ""} onChange={(e) => setParam("severity", e.target.value)}>
                <option value="">Any severity</option>
                <option value="critical">Critical</option>
                <option value="warning">Warning</option>
              </Select>
            </Field>
          )}
          {filters.includes("lifecycle") && (
            <>
              <Field label="Warranty" htmlFor="sr-warranty">
                <Select id="sr-warranty" value={params.warranty ?? ""} onChange={(e) => setParam("warranty", e.target.value)}>
                  {WARRANTY_FILTERS.map(([v, label]) => (
                    <option key={v} value={v}>
                      {label}
                    </option>
                  ))}
                </Select>
              </Field>
              <Field label="OS support" htmlFor="sr-support">
                <Select id="sr-support" value={params.support ?? ""} onChange={(e) => setParam("support", e.target.value)}>
                  {SUPPORT_FILTERS.map(([v, label]) => (
                    <option key={v} value={v}>
                      {label}
                    </option>
                  ))}
                </Select>
              </Field>
            </>
          )}
          {filters.includes("devicecounts") && (
            <Field
              label="One row for each of the"
              htmlFor="sr-breakdown"
              hint="Each send covers the month (UTC) before it. Send on day 2 or later, so that the month is over in UTC too."
            >
              <Select id="sr-breakdown" value={params.breakdown ?? ""} onChange={(e) => setParam("breakdown", e.target.value)}>
                {BREAKDOWNS.map(([v, label]) => (
                  <option key={v} value={v}>
                    {label}
                  </option>
                ))}
              </Select>
            </Field>
          )}
          {filters.includes("health") && (
            <>
              <TextField
                label="Not seen for (days)"
                type="number"
                min={0}
                max={3650}
                value={params.offlineDays ?? ""}
                onChange={(e) => setParam("offlineDays", num(e.target.value))}
              />
              <TextField
                label="Fullest disk at least (%)"
                type="number"
                min={0}
                max={100}
                value={params.diskPercent ?? ""}
                onChange={(e) => setParam("diskPercent", num(e.target.value))}
              />
            </>
          )}
        </div>
        <TextField
          label="Send to"
          value={recipients}
          onChange={(e) => setRecipients(e.target.value)}
          required
          hint="Email addresses, separated by commas. Up to 20."
          error={fieldError(save.error, "recipients")}
        />
        <div className="grid gap-4 sm:grid-cols-2">
          <Field label="Format" htmlFor="sr-format">
            <Select id="sr-format" value={format} onChange={(e) => setFormat(e.target.value as "csv" | "html")}>
              <option value="csv">CSV file attached</option>
              <option value="html">Table in the message</option>
            </Select>
          </Field>
          <Field label="Repeats" htmlFor="sr-kind">
            <Select id="sr-kind" value={kind} onChange={(e) => setKind(e.target.value as ScheduleKind)}>
              <option value="daily">Daily</option>
              <option value="weekly">Weekly</option>
              <option value="monthly">Monthly</option>
            </Select>
          </Field>
          <TextField label="Time" type="time" value={at} onChange={(e) => setAt(e.target.value)} required hint="In the time zone of the site, or of the organization." />
          {kind === "monthly" && (
            <TextField label="Day of the month" type="number" min={1} max={31} value={dayOfMonth} onChange={(e) => setDayOfMonth(Number(e.target.value))} />
          )}
        </div>
        {kind === "weekly" && (
          <div role="group" aria-label="Days" className="flex flex-wrap gap-3">
            {DAY_NAMES.map((n, d) => (
              <label key={n} className="flex items-center gap-1 text-sm">
                <input type="checkbox" checked={days.includes(d)} onChange={(e) => setDays(e.target.checked ? [...days, d].sort() : days.filter((x) => x !== d))} />
                {n}
              </label>
            ))}
          </div>
        )}
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" className="size-4 accent-accent" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} />
          Send on schedule
        </label>
        <p className="text-xs text-muted">Saving asks you to confirm a second factor. Each send is recorded in the audit log.</p>
        <InlineError error={save.error} fields={["name", "reportName", "recipients", "schedule"]} />
        <div className="flex justify-end gap-2">
          <Button type="button" onClick={onClose}>
            Close
          </Button>
          <Button type="submit" variant="primary" loading={save.isPending}>
            Save
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
