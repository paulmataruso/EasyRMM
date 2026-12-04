import { useState, type FormEvent } from "react";
import { errorMessage } from "../../../api/client";
import { saveFile } from "./EventlogTools";
import type { Device, EventlogChannel, EventlogManageRequest, EventlogMode, EventlogResult } from "../../../api/types";
import { Alert, Button, Card, Field, Input, KeyValueList, Select } from "../../../components/ui";
import { Dialog } from "../../../components/Dialog";
import { isSecurityChannel, nearFullText, policyText, sizeText } from "./eventlogText";
import { startManage } from "./runOp";

const MIB = 1 << 20;

export const MODE_TEXT: Record<EventlogMode, string> = {
  overwrite: "Overwrite events as needed",
  archive: "Archive the log when full",
  keep: "Do not overwrite events",
};

/** The log's mode as the channel list reports it: retention off is overwrite, retention with auto-backup is archive. */
export function modeOf(c: EventlogChannel): EventlogMode {
  if (!c.retention) return "overwrite";
  return c.autoBackup ? "archive" : "keep";
}

/** Windows does not let these be turned off. */
const ALWAYS_ON = ["application", "system", "security"];

/** Warnings shown before a change and recorded as read (ADR-0068, Channel settings). */
export function warningsFor(c: EventlogChannel, next: { mode: EventlogMode; enabled: boolean; sizeMiB: number }): string[] {
  const out: string[] = [];
  if (next.mode === "keep" && modeOf(c) !== "keep") out.push("A full log that cannot overwrite records nothing more until it is cleared.");
  if (next.mode === "archive" && modeOf(c) !== "archive") out.push("Archiving keeps every full log as a file, with no limit. Watch the free space on the computer's disk.");
  if (next.enabled && !c.enabled && (c.type === "analytic" || c.type === "debug")) out.push("Turning on an analytic or debug log clears its events and starts a trace session that uses the computer.");
  if (!next.enabled && c.enabled) out.push("A log that is turned off records nothing. Some security tools write their events to logs like this one.");
  if (isSecurityChannel(c.name) && next.sizeMiB * MIB < (c.maxSize ?? 0) - 1) out.push("Making the Security log smaller loses its oldest events sooner.");
  return out;
}

/**
 * Settings and clearing for one log (ADR-0068, Channel settings and Clearing a log). A change asks for a second factor and
 * says what it did on the computer; a clear saves the log to a file on the computer first and asks for the computer's and the
 * log's names. The Security log is only ever set to overwrite as needed, and has its own permission.
 */
export function ManageChannel({ device, channel, crash, onChanged }: {
  device: Device;
  channel: EventlogChannel;
  crash?: { value: number; set: boolean; free?: number };
  onChanged: () => void;
}) {
  const security = isSecurityChannel(channel.name);
  const alwaysOn = ALWAYS_ON.includes(channel.name.toLowerCase());
  // Windows ships logs of sizes that are not whole MiB (1,052,672 bytes), so the field is text and "changed" means edited.
  const initialSize = String(Math.round(((channel.maxSize ?? MIB) / MIB) * 100) / 100);
  const [sizeField, setSizeField] = useState(initialSize);
  const sizeMiB = Number(sizeField);
  const [mode, setMode] = useState<EventlogMode>(modeOf(channel));
  const [enabled, setEnabled] = useState(channel.enabled);
  const [agreed, setAgreed] = useState(false);
  const [typedDevice, setTypedDevice] = useState("");
  const [typedChannel, setTypedChannel] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [last, setLast] = useState<{ runId: string; result: EventlogResult } | null>(null);
  const [clearOpen, setClearOpen] = useState(false);

  const sizeChanged = sizeField !== initialSize;
  const changed = sizeChanged || mode !== modeOf(channel) || enabled !== channel.enabled;
  const warnings = warningsFor(channel, { mode, enabled, sizeMiB });
  const needsTyped = security && sizeChanged;
  const sizeBad = !Number.isFinite(sizeMiB) || sizeMiB < 1 || sizeMiB > 4096;
  const crashStops = !!crash?.set && (crash.value === 1 || crash.value === 2);
  const keepRefused = mode === "keep" && modeOf(channel) !== "keep" && crashStops && !security;
  const canClear = (channel.type === "admin" || channel.type === "operational") && channel.state !== "denied";

  async function send(req: EventlogManageRequest) {
    setBusy(true);
    setError(null);
    try {
      const { run, result } = await startManage(device.id, req);
      const r = await result;
      setLast({ runId: run.runId, result: r });
      if (r.state !== "reported") setError(r.reason || "The computer did not report the change.");
      setAgreed(false);
      setTypedDevice("");
      setTypedChannel("");
      onChanged();
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  }

  function apply(e: FormEvent) {
    e.preventDefault();
    if (!changed || sizeBad || keepRefused) return;
    const setting: NonNullable<EventlogManageRequest["setting"]> = {};
    if (sizeChanged) setting.maxSize = Math.round(sizeMiB * MIB);
    if (mode !== modeOf(channel)) setting.mode = mode;
    if (enabled !== channel.enabled) setting.enabled = enabled;
    void send({ op: "configure", channel: channel.name, setting, agreed, typedDevice, typedChannel });
  }

  const change = last?.result.change;
  const cleared = last?.result.cleared;
  const backupFile = last?.result.files?.find((f) => f.kind === "backup");
  const when = (s: { enabled: boolean; maxSize: number; mode: string }) =>
    `${sizeText(s.maxSize)}, ${s.mode ? MODE_TEXT[s.mode as EventlogMode].toLowerCase() : "unknown retention"}, ${s.enabled ? "on" : "off"}`;

  return (
    <Card title={`Manage ${channel.name}`}>
      <div className="flex flex-col gap-3 text-sm">
        {security && crash?.set && (
          <Alert tone={crashStops ? "danger" : "info"} title="CrashOnAuditFail">
            {crash.value === 2
              ? "This computer stopped because its Security log could not record. Only administrators can sign in until the log is cleared and the policy is reset."
              : crash.value === 1
                ? "This computer stops if its Security log fills and cannot overwrite."
                : "This computer does not stop when its Security log is full."}
            {crashStops && modeOf(channel) !== "overwrite" && " The log is set not to overwrite: choose Overwrite events as needed."}
          </Alert>
        )}
        {(channel.size !== undefined || crash?.free !== undefined) && (
          <p className="text-xs text-muted" aria-label="Log use">
            {channel.size !== undefined && `The log file holds ${sizeText(channel.size)} of ${sizeText(channel.maxSize)}. `}
            {crash?.free !== undefined && `${sizeText(crash.free)} is free on the disk that holds the logs.`}
          </p>
        )}
        {nearFullText(channel) && (
          <Alert tone="warn" title="The log is nearly full">
            {nearFullText(channel)}
          </Alert>
        )}
        {policyText(channel.policy) && (
          <Alert tone="info" title="Set by Group Policy">
            Group Policy sets this log's {policyText(channel.policy)}. A change made here is put back at the next policy refresh: change the policy instead.
          </Alert>
        )}
        <form className="flex flex-col gap-3" onSubmit={apply}>
          <div className="flex flex-wrap items-end gap-3">
            <Field label="Maximum size (MiB)" htmlFor="ev-size">
              <Input id="ev-size" type="number" min={1} max={4096} step="any" className="w-32" value={sizeField} onChange={(e) => setSizeField(e.target.value)} aria-invalid={sizeBad || undefined} />
            </Field>
            <Field label="When the log is full" htmlFor="ev-mode">
              <Select id="ev-mode" value={mode} onChange={(e) => setMode(e.target.value as EventlogMode)} className="w-64">
                {(Object.keys(MODE_TEXT) as EventlogMode[])
                  .filter((m) => !security || m === "overwrite")
                  .map((m) => (
                    <option key={m} value={m}>
                      {MODE_TEXT[m]}
                    </option>
                  ))}
              </Select>
            </Field>
            <label className="flex items-center gap-2 pb-2 text-sm">
              <input type="checkbox" checked={enabled} disabled={alwaysOn} onChange={(e) => setEnabled(e.target.checked)} />
              Log is on{alwaysOn && <span className="text-muted"> (Windows keeps this one on)</span>}
            </label>
          </div>
          {security && <p className="text-xs text-muted">The Security log is only set to overwrite events as needed: a full log that cannot overwrite can stop the computer.</p>}
          {keepRefused && <p className="text-xs text-danger">This computer stops when its Security log cannot record, so no log is set not to overwrite through EasyRMM.</p>}
          {warnings.map((w) => (
            <Alert key={w} tone="warn">
              {w}
            </Alert>
          ))}
          {needsTyped && (
            <div className="flex flex-wrap gap-3">
              <Field label="Type the computer's name" htmlFor="ev-td">
                <Input id="ev-td" value={typedDevice} onChange={(e) => setTypedDevice(e.target.value)} autoComplete="off" placeholder={device.name} />
              </Field>
              <Field label="Type the log's name" htmlFor="ev-tc">
                <Input id="ev-tc" value={typedChannel} onChange={(e) => setTypedChannel(e.target.value)} autoComplete="off" placeholder={channel.name} />
              </Field>
            </div>
          )}
          <label className="flex items-center gap-2 text-xs">
            <input type="checkbox" checked={agreed} onChange={(e) => setAgreed(e.target.checked)} />I have read what this change does. It is recorded and asks for your second factor.
          </label>
          <div className="flex flex-wrap gap-2">
            <Button type="submit" variant="primary" disabled={busy || !changed || sizeBad || keepRefused || !agreed || (needsTyped && (!typedDevice || !typedChannel))}>
              {busy ? "Changing…" : "Apply"}
            </Button>
            {canClear && (
              <Button type="button" variant="danger" disabled={busy} onClick={() => setClearOpen(true)}>
                Clear this log…
              </Button>
            )}
          </div>
        </form>
        {error && (
          <Alert tone="danger" title="The log was not changed">
            {error}
          </Alert>
        )}
        {change && (
          <Alert tone={change.applied ? "ok" : "warn"} title={change.applied ? "Changed on the computer" : "Nothing was changed"}>
            <KeyValueList
              items={[
                ["Before", when(change.before)],
                ["Now", when(change.after)],
                ...(change.note ? ([["Why", change.note]] as [string, string][]) : []),
              ]}
            />
            {change.applied && last && (
              <Button
                type="button"
                variant="secondary"
                size="sm"
                disabled={busy}
                className="mt-2"
                onClick={() => void send({ op: "undo", channel: channel.name, previousRunId: last.runId, agreed: true })}
              >
                Undo this change
              </Button>
            )}
          </Alert>
        )}
        {cleared && (
          <Alert tone={cleared.cleared && !cleared.note ? "ok" : cleared.cleared ? "danger" : "warn"} title={cleared.cleared ? "Log cleared" : "The log was not cleared"}>
            <KeyValueList
              items={[
                ["Events before", `${cleared.countBefore.toLocaleString()} (${sizeText(cleared.sizeBefore)})`],
                ["Events now", cleared.countAfter.toLocaleString()],
                ...(cleared.backup
                  ? ([
                      ["Backup on the computer", `${cleared.backup} (${sizeText(cleared.backupSize)}), kept 30 days in the EasyRMM-backups folder next to the logs`],
                      ["Backup SHA-256", cleared.backupSha256 ?? ""],
                    ] as [string, string][])
                  : []),
                ...(cleared.note ? ([["Note", cleared.note]] as [string, string][]) : []),
              ]}
            />
            {backupFile && (
              <div className="mt-2 flex flex-wrap items-center gap-2">
                <Button
                  size="sm"
                  disabled={backupFile.status !== "ready"}
                  onClick={() => void saveFile(backupFile).catch((e: unknown) => setError(errorMessage(e)))}
                >
                  Download the backup (zip)
                </Button>
                <span className="text-xs text-muted">
                  Needs permission to see sensitive data and a second factor. The server keeps its copy until {new Date(backupFile.expiresAt).toLocaleString()}.
                </span>
              </div>
            )}
            {cleared.cleared && cleared.backup && !backupFile && (
              <p className="mt-2 text-xs text-muted">The backup is on the computer only: to fetch it, use the computer's files.</p>
            )}
          </Alert>
        )}
      </div>
      <Dialog
        open={clearOpen}
        onClose={() => setClearOpen(false)}
        title={`Clear ${channel.name}?`}
        description="The log is saved to a file on the computer first, then emptied. Windows records the clear, and EasyRMM records who did it."
        footer={
          <>
            <Button variant="ghost" onClick={() => setClearOpen(false)}>
              Cancel
            </Button>
            <Button
              variant="danger"
              disabled={busy || !agreed || typedDevice.toLowerCase() !== device.name.toLowerCase() || typedChannel.toLowerCase() !== channel.name.toLowerCase()}
              onClick={() => {
                setClearOpen(false);
                void send({ op: "clear", channel: channel.name, agreed, typedDevice, typedChannel });
              }}
            >
              Clear the log
            </Button>
          </>
        }
      >
        <div className="flex flex-col gap-3 text-sm">
          {security && <Alert tone="danger">Clearing the Security log removes the record of every sign-in and change on this computer.</Alert>}
          <p>
            The backup is kept 30 days on the computer, and a copy of up to 64 MiB packed is kept 24 hours on the server for download. A log larger than the free space on its disk minus 1 GiB is not cleared. Clearing opens a Log cleared alert.
          </p>
          <Field label="Type the computer's name" htmlFor="ev-cd">
            <Input id="ev-cd" value={typedDevice} onChange={(e) => setTypedDevice(e.target.value)} autoComplete="off" placeholder={device.name} />
          </Field>
          <Field label="Type the log's name" htmlFor="ev-cc">
            <Input id="ev-cc" value={typedChannel} onChange={(e) => setTypedChannel(e.target.value)} autoComplete="off" placeholder={channel.name} />
          </Field>
          <label className="flex items-center gap-2 text-xs">
            <input type="checkbox" checked={agreed} onChange={(e) => setAgreed(e.target.checked)} />I understand this empties the log. It asks for your second factor.
          </label>
        </div>
      </Dialog>
    </Card>
  );
}
