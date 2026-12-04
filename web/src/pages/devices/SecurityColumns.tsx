import { useId } from "react";
import type { Device } from "../../api/types";
import { Badge, Field, Select } from "../../components/ui";
import type { Tone } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";

// The Devices list's compliance (ADR-0078), Defender (ADR-0074) and backup (ADR-0077) columns and filters. The group
// page shows the same cells. Each reads what the server already stored; none starts a job.

export const DEFENDER_STATES: Record<string, { label: string; tone: Tone; title: string }> = {
  protected: { label: "Protected", tone: "ok", title: "Real-time protection and Tamper Protection are on and the signatures are current." },
  passive: { label: "Passive", tone: "neutral", title: "Another antivirus product is the active one; Defender runs in passive mode." },
  off: { label: "Protection off", tone: "danger", title: "Real-time protection is off." },
  tamper_off: { label: "Tamper Protection off", tone: "warn", title: "Tamper Protection is off." },
  signatures_old: { label: "Signatures old", tone: "warn", title: "The signatures are a week old or more." },
};

export const BACKUP_STATES: Record<string, { label: string; tone: Tone; title: string }> = {
  ok: { label: "Backed up", tone: "ok", title: "A successful backup in the last 24 hours." },
  stale: { label: "Stale", tone: "warn", title: "The last successful backup was one to two days ago." },
  failed: { label: "Failed", tone: "danger", title: "The last backup failed and no success followed." },
  overdue: { label: "Overdue", tone: "danger", title: "No successful backup for two days or more, or never." },
  not_configured: { label: "Not configured", tone: "warn", title: "Windows Server Backup is installed with no schedule." },
};

export const DEFENDER_FILTERS: { value: string; label: string }[] = [
  { value: "attention", label: "Needs attention" },
  { value: "off", label: "Protection off" },
  { value: "tamper_off", label: "Tamper Protection off" },
  { value: "signatures_old", label: "Signatures old" },
  { value: "passive", label: "Passive" },
  { value: "protected", label: "Protected" },
];

export const BACKUP_FILTERS: { value: string; label: string }[] = [
  { value: "attention", label: "Needs attention" },
  { value: "failed", label: "Failed" },
  { value: "overdue", label: "Overdue" },
  { value: "not_configured", label: "Not configured" },
  { value: "stale", label: "Stale" },
  { value: "ok", label: "Backed up" },
];

const dash = <span className="text-muted">—</span>;

/** Its stored compliance results: how many do not meet, out of how many, and when the newest was read. */
export function ComplianceCell({ device }: { device: Pick<Device, "compliance"> }) {
  const c = device.compliance;
  if (!c) return dash;
  return (
    <>
      <Badge tone={c.failing > 0 ? "danger" : "ok"} className="tabular-nums" title={`${c.failing.toLocaleString()} of ${c.total.toLocaleString()} stored results do not meet.`}>
        {c.failing > 0 ? `${c.failing.toLocaleString()} not meeting` : "Meets"}
      </Badge>
      <span className="block text-xs text-muted" title={formatDateTime(c.checkedAt)}>
        {formatRelative(c.checkedAt)}
      </span>
    </>
  );
}

/** Defender's state from its last stored status. */
export function DefenderCell({ device }: { device: Pick<Device, "defender"> }) {
  const s = device.defender ? DEFENDER_STATES[device.defender] : undefined;
  if (!s) return dash;
  return (
    <Badge tone={s.tone} title={s.title}>
      {s.label}
    </Badge>
  );
}

/** The state of its Windows Server Backup from its last stored status. */
export function BackupCell({ device }: { device: Pick<Device, "backup"> }) {
  const s = device.backup ? BACKUP_STATES[device.backup] : undefined;
  if (!s) return dash;
  return (
    <Badge tone={s.tone} title={s.title}>
      {s.label}
    </Badge>
  );
}

function FilterSelect({ label, any, value, options, onChange }: { label: string; any: string; value: string; options: { value: string; label: string }[]; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <Field label={label} htmlFor={id} className="min-w-40">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">{any}</option>
        {options.map((f) => (
          <option key={f.value} value={f.value}>
            {f.label}
          </option>
        ))}
      </Select>
    </Field>
  );
}

/** Devices by Defender's state (ADR-0074). */
export function DefenderSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  return <FilterSelect label="Defender" any="Any Defender state" value={value} options={DEFENDER_FILTERS} onChange={onChange} />;
}

/** Devices by their Windows backup's state (ADR-0077). */
export function BackupSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  return <FilterSelect label="Backup" any="Any backup state" value={value} options={BACKUP_FILTERS} onChange={onChange} />;
}
