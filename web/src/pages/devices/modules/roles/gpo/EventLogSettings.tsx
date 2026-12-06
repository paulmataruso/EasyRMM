import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Button, Card, InlineError, SelectField, TextField } from "../../../../../components/ui";
import { SkeletonTable } from "../../skeletons";
import { failureText } from "../../winmod";
import { EditChangeDialog } from "./EditChangeDialog";
import type { EditRequest, SecurityModel, SecuritySetting } from "./editing";
import { useEditModel } from "./SecurityPanel";
import type { Gpo } from "./types";

/** The three logs GptTmpl.inf has a section for. The ids are the server's (secedit catalogue): EventLog<Key><Setting>. */
export const EVENT_LOGS = [
  { key: "System", label: "System log" },
  { key: "Security", label: "Security log" },
  { key: "Application", label: "Application log" },
] as const;

export const LOG_SIZE_MIN = 64;
export const LOG_SIZE_MAX = 4194240;
export const LOG_SIZE_STEP = 64;
export const DAYS_MAX = 365;

const RETENTION = [
  { value: "0", label: "Overwrite events as needed" },
  { value: "1", label: "Overwrite events older than the number of days" },
  { value: "2", label: "Do not overwrite events (clear the log by hand)" },
];

/** One log's four fields as text. An empty text is "Not configured". */
export interface LogForm {
  size: string;
  method: string;
  days: string;
  guest: string;
}

const FIELDS = ["size", "method", "days", "guest"] as const;
type Field = (typeof FIELDS)[number];
const SUFFIX: Record<Field, string> = { size: "MaximumLogSize", method: "Retention", days: "RetentionDays", guest: "RestrictGuest" };

const settingId = (log: string, f: Field) => `EventLog${log}${SUFFIX[f]}`;

/** What a log's form says about itself: the first thing wrong with the size and with the number of days. */
export function logProblems(f: LogForm): { size?: string; days?: string } {
  const out: { size?: string; days?: string } = {};
  if (f.size.trim() !== "") {
    const n = Number(f.size);
    if (!Number.isInteger(n)) out.size = "Give a whole number of KB.";
    else if (n < LOG_SIZE_MIN || n > LOG_SIZE_MAX) out.size = `From ${LOG_SIZE_MIN} to ${LOG_SIZE_MAX} KB.`;
    else if (n % LOG_SIZE_STEP !== 0) out.size = `A multiple of ${LOG_SIZE_STEP} KB.`;
  }
  if (f.method === "1" || f.days.trim() !== "") {
    const n = Number(f.days);
    if (f.days.trim() === "" || !Number.isInteger(n)) out.days = "Give a whole number of days.";
    else if (n < 1 || n > DAYS_MAX) out.days = `From 1 to ${DAYS_MAX} days.`;
  }
  return out;
}

/** A log's form from the settings the server read. */
export function logForm(settings: SecuritySetting[], log: string): LogForm {
  const text = (f: Field) => {
    const s = settings.find((x) => x.id === settingId(log, f));
    return s?.present && s.value !== null ? String(s.value) : "";
  };
  return { size: text("size"), method: text("method"), days: text("days"), guest: text("guest") };
}

/** The settings to send for a log: what differs from the file. An emptied field that was set is taken out of the file. */
export function logOps(settings: SecuritySetting[], log: string, now: LogForm): { id: string; value?: number; remove?: true }[] {
  const was = logForm(settings, log);
  const ops: { id: string; value?: number; remove?: true }[] = [];
  for (const f of FIELDS) {
    if (now[f] === was[f]) continue;
    // Days only travel with the method that uses them; with another method the file keeps its days as they were.
    if (f === "days" && now.method !== "1" && now.days.trim() === "") continue;
    if (now[f].trim() === "") ops.push({ id: settingId(log, f), remove: true });
    else ops.push({ id: settingId(log, f), value: Number(now[f]) });
  }
  return ops;
}

function LogCard({ device, gpo, settings, log, label, canEdit }: { device: Device; gpo: Gpo; settings: SecuritySetting[]; log: string; label: string; canEdit: boolean }) {
  const [form, setForm] = useState<LogForm>(() => logForm(settings, log));
  const [request, setRequest] = useState<EditRequest | null>(null);
  const problems = logProblems(form);
  const ops = logOps(settings, log, form);
  const set = (f: Field) => (e: { target: { value: string } }) => setForm({ ...form, [f]: e.target.value });
  return (
    <Card title={label}>
      <div className="flex flex-col gap-3">
        <TextField
          label="Maximum size (KB)"
          value={form.size}
          onChange={set("size")}
          inputMode="numeric"
          disabled={!canEdit}
          hint={`In steps of ${LOG_SIZE_STEP} KB, from ${LOG_SIZE_MIN} to ${LOG_SIZE_MAX}. Empty leaves it not configured.`}
          error={problems.size}
        />
        <SelectField label="Retention method" value={form.method} onChange={set("method")} disabled={!canEdit}>
          <option value="">Not configured</option>
          {RETENTION.map((o) => <option key={o.value} value={o.value}>{o.label}</option>)}
        </SelectField>
        {form.method === "1" && (
          <TextField label="Keep events for (days)" value={form.days} onChange={set("days")} inputMode="numeric" disabled={!canEdit} hint={`From 1 to ${DAYS_MAX}.`} error={problems.days} />
        )}
        <SelectField label="Prevent local guests from accessing the log" value={form.guest} onChange={set("guest")} disabled={!canEdit}>
          <option value="">Not configured</option>
          <option value="1">Enabled</option>
          <option value="0">Disabled</option>
        </SelectField>
        {canEdit && (
          <div>
            <Button
              variant="primary"
              disabled={ops.length === 0 || Boolean(problems.size) || Boolean(problems.days)}
              onClick={() => setRequest({ gpoId: gpo.id, area: "security", security: { settings: ops } })}
            >
              Review and save…
            </Button>
          </div>
        )}
      </div>
      {request && <EditChangeDialog device={device} gpo={gpo} request={request} title={`${label}: event log settings`} onClose={() => setRequest(null)} />}
    </Card>
  );
}

/**
 * The Event Log settings of a GPO: for the System, Security and Application logs, the maximum size, the retention method and days, and
 * whether local guests are kept out. They live in GptTmpl.inf, so they take the same reviewed edit as the other Security Settings.
 */
export function EventLogSettings({ device, gpo, canEdit }: { device: Device; gpo: Gpo; canEdit: boolean }) {
  const { read, model } = useEditModel<SecurityModel>(device, gpo, "security");
  const m = model.data ?? null;
  return (
    <div className="flex flex-col gap-3">
      <InlineError error={read.error ?? model.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!m && !read.data?.failure && !model.error && <SkeletonTable columns={2} rows={4} />}
      {m && (
        <>
          <p className="text-xs text-muted">
            {m.hasFile ? "From this GPO's security settings file." : "This GPO has no security settings file yet; the first change makes one."} Anything not listed here is kept as it is.
          </p>
          {EVENT_LOGS.map((l) => (
            <LogCard key={`${l.key}-${read.data?.finishedAt ?? ""}`} device={device} gpo={gpo} settings={m.settings} log={l.key} label={l.label} canEdit={canEdit} />
          ))}
        </>
      )}
    </div>
  );
}
