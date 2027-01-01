import { useState } from "react";
import { api, fieldError } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { LogSettings, LogSettingsValues } from "../../api/types";
import { useToast } from "../../components/Toast";
import { Alert, Button, InlineError, SelectField, TextField } from "../../components/ui";
import { formatSize } from "../../lib/format";

const RETENTION = [7, 14, 30, 60, 90, 180, 365];
const MIB = 1 << 20;
const GIB = 1 << 30;

interface Draft {
  retention: string;
  mode: string;
  device: string;
  org: string;
  cap: string;
  share: string;
}

const toDraft = (v: LogSettingsValues): Draft => ({
  retention: v.retentionDays === null ? "" : String(v.retentionDays),
  mode: v.mode ?? "",
  device: v.deviceDailyBytes === null ? "" : String(Math.round(v.deviceDailyBytes / MIB)),
  org: v.organizationDailyBytes === null ? "" : String(Math.round(v.organizationDailyBytes / MIB)),
  cap: v.maxSizeBytes === null ? "" : String(Math.round(v.maxSizeBytes / GIB)),
  share: v.sharePercent === null ? "" : String(v.sharePercent),
});

/**
 * The retention, mode, limits and share of the platform's log settings, or of an organization's own (`inherits`), where
 * a blank value takes the platform's.
 */
export function LogValuesForm({ path, settings, inherits, onDone }: { path: string; settings: LogSettings; inherits: boolean; onDone?: () => void }) {
  const toast = useToast();
  const [d, setD] = useState<Draft>(() => toDraft(settings.set));
  const save = useApiMutation(
    (v: LogSettingsValues) => api.put<LogSettings>(path, v),
    {
      invalidate: [path, "/settings/logs", "/logs/usage", "/audit"],
      onSuccess: () => {
        toast.success("Saved.");
        onDone?.();
      },
    },
  );
  const num = (s: string) => (s.trim() === "" ? null : Number(s) * MIB);
  const submit = () =>
    save.mutate({
      retentionDays: d.retention === "" ? null : Number(d.retention),
      mode: d.mode === "" ? null : (d.mode as "store" | "forward"),
      deviceDailyBytes: num(d.device),
      organizationDailyBytes: num(d.org),
      // The cap is the platform's; an organization's own row never carries one.
      maxSizeBytes: inherits || d.cap.trim() === "" ? null : Number(d.cap) * GIB,
      sharePercent: d.share.trim() === "" ? null : Number(d.share),
    });
  const e = settings.effective;
  const blank = inherits ? "Inherit" : "Default";
  const err = (f: string) => fieldError(save.error, f);
  return (
    <form
      className="space-y-4"
      noValidate
      onSubmit={(ev) => {
        ev.preventDefault();
        submit();
      }}
    >
      <div className="grid grid-cols-1 gap-3 sm:grid-cols-2 xl:grid-cols-4">
        <SelectField
          label="Keep logs for"
          value={d.retention}
          onChange={(ev) => setD({ ...d, retention: ev.target.value })}
          error={err("retentionDays")}
          hint={`In effect: ${e.retentionDays} days, counted from receipt. A longer time applies to logs received from then on.`}
        >
          <option value="">{blank}</option>
          {RETENTION.map((n) => (
            <option key={n} value={n}>
              {n} days
            </option>
          ))}
        </SelectField>
        <SelectField
          label="Mode"
          value={d.mode}
          onChange={(ev) => setD({ ...d, mode: ev.target.value })}
          error={err("mode")}
          hint={e.mode === "forward" ? "In effect: forward only." : "In effect: kept and searchable."}
        >
          <option value="">{blank}</option>
          <option value="store">Keep and forward</option>
          <option value="forward">Forward only, do not keep</option>
        </SelectField>
        <TextField
          label="Most per device a day (MiB)"
          inputMode="numeric"
          value={d.device}
          onChange={(ev) => setD({ ...d, device: ev.target.value.replace(/\D/g, "") })}
          error={err("deviceDailyBytes")}
          hint={`In effect: ${formatSize(e.deviceDailyBytes)} compressed. What a device sends past it is dropped, and counted.`}
        />
        <TextField
          label="Most per organization a day (MiB)"
          inputMode="numeric"
          value={d.org}
          onChange={(ev) => setD({ ...d, org: ev.target.value.replace(/\D/g, "") })}
          error={err("organizationDailyBytes")}
          hint={e.organizationDailyBytes > 0 ? `In effect: ${formatSize(e.organizationDailyBytes)}.` : "In effect: no limit."}
        />
        {!inherits && (
          <TextField
            label="Size cap for the store (GiB)"
            inputMode="numeric"
            value={d.cap}
            onChange={(ev) => setD({ ...d, cap: ev.target.value.replace(/\D/g, "") })}
            error={err("maxSizeBytes")}
            hint={e.maxSizeBytes > 0 ? `In effect: ${formatSize(e.maxSizeBytes)}. Past it, nothing is stored for anyone.` : "In effect: no cap. The free-space floor still applies."}
          />
        )}
        <TextField
          label={inherits ? "Share of the disk (%)" : "Share of the disk for each organization (%)"}
          inputMode="numeric"
          value={d.share}
          onChange={(ev) => setD({ ...d, share: ev.target.value.replace(/\D/g, "") })}
          error={err("sharePercent")}
          hint={
            e.sharePercent > 0
              ? `In effect: ${e.sharePercent}%. Past 90% of the usable disk, an organization over it is refused first.`
              : "In effect: twice its part of all computers. Past 90% of the usable disk, an organization over it is refused first."
          }
        />
      </div>
      {d.mode === "forward" && (
        <Alert tone="warn">With forward only, logs are not searchable here and the device&apos;s Logs tab stays empty. They reach your syslog destinations and are held at most seven days.</Alert>
      )}
      <InlineError error={save.error} fields={["retentionDays", "mode", "deviceDailyBytes", "organizationDailyBytes", "maxSizeBytes", "sharePercent"]} />
      <div className="flex justify-end gap-2">
        <Button type="submit" variant="primary" loading={save.isPending}>
          Save
        </Button>
      </div>
    </form>
  );
}
