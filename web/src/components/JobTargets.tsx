import { useEffect, useState } from "react";
import { api } from "../api/client";
import type { TargetPreview } from "../api/types";
import { plural } from "../lib/format";
import { Alert, InlineError, SelectField, Spinner, TextField } from "./ui";

/** An organization, a site or a device group, or devices named one by one: what a job is for (ADR-0064, Targets). */
export type JobTarget =
  | { kind: "devices"; devices: { id: string; name: string }[] }
  | { kind: "organization" | "site" | "group"; id: string; label: string }
  /** The devices of an organization (id) that carry a tag. */
  | { kind: "tag"; id: string; tag: string; label: string };

/** What a preview is asked for: a registry change (with a .reg file, base64, for an import), or one script. */
export type PreviewFor = { purpose: "registry"; file?: string } | { purpose: "script"; scriptId: string };

/** The selection of a target, or null for devices named one by one. */
export const selectionOf = (t: JobTarget) => (t.kind === "devices" ? null : t.kind === "tag" ? { kind: t.kind, id: t.id, tag: t.tag } : { kind: t.kind, id: t.id });

export const targetText = (t: JobTarget) => (t.kind === "devices" ? plural(t.devices.length, "chosen device") : t.label);

/**
 * What a selection resolves to for a kind of job, and which devices it leaves out. Devices named one by one have no
 * selection to count; with a .reg file, the answer says what the file does.
 */
export function previewTargets(selection: { kind: string; id: string; tag?: string } | null, what: PreviewFor): Promise<TargetPreview> {
  return api.post<TargetPreview>("/job-targets/preview", {
    ...(selection ? { selection } : {}),
    purpose: what.purpose,
    ...(what.purpose === "script" ? { scriptId: what.scriptId } : what.file ? { file: what.file } : {}),
  });
}

export interface TargetState {
  /** The answer for the target and the job asked about now; null while it is being read. */
  current: { counts: TargetPreview | null; error: unknown } | null;
  /** Counting is under way. */
  reading: boolean;
  /** The number of devices that will run it: the chosen devices, or what the selection resolves to. */
  willRun: number;
  /** Counts again (after the server says the selection changed). */
  reload: () => void;
}

/**
 * Counts a target for the job asked about. A device chosen one by one counts as itself; a selection is read from the
 * server, again whenever the job asked about changes.
 */
export function useTargetPreview(open: boolean, target: JobTarget, what: PreviewFor | null): TargetState {
  const selection = selectionOf(target);
  const [n, setN] = useState(0);
  const [answer, setAnswer] = useState<{ for: string; counts: TargetPreview | null; error: unknown } | null>(null);
  const importing = what?.purpose === "registry" && !!what.file;
  const askKey = `${selection ? `${selection.kind}:${selection.id}:${selection.tag ?? ""}` : "devices"}:${n}:${what ? (what.purpose === "script" ? what.scriptId : (what.file?.length ?? 0)) : "-"}`;
  const asks = open && what !== null && (selection !== null || importing);
  useEffect(() => {
    if (!asks || !what) return;
    let live = true;
    previewTargets(selection, what).then(
      (counts) => live && setAnswer({ for: askKey, counts, error: null }),
      (error: unknown) => live && setAnswer({ for: askKey, counts: null, error }),
    );
    return () => {
      live = false;
    };
    // The target and the job are read from the key.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [asks, askKey]);
  const current = answer?.for === askKey ? answer : null;
  return {
    current,
    reading: asks && current === null,
    willRun: target.kind === "devices" ? target.devices.length : (current?.counts?.willRun ?? 0),
    reload: () => setN((x) => x + 1),
  };
}

/**
 * The target of a job: chosen when there are several, what it resolves to in a sentence, and the devices one by one
 * (which will run it, which are left out and why). One component for the registry change and the Run script dialog.
 */
export function TargetPicker({ targets, which, onWhich, state }: { targets: JobTarget[]; which: number; onWhich: (i: number) => void; state: TargetState }) {
  const target = targets[Math.min(which, targets.length - 1)]!;
  const { current, reading } = state;
  const counts = current?.counts;
  return (
    <div className="flex flex-col gap-3">
      {targets.length > 1 ? (
        <SelectField label="Devices" value={String(which)} onChange={(e) => onWhich(Number(e.target.value))}>
          {targets.map((t, i) => (
            <option key={i} value={i}>
              {targetText(t)}
            </option>
          ))}
        </SelectField>
      ) : (
        <p className="text-sm">
          <span className="text-muted">Devices </span>
          <strong>{targetText(target)}</strong>
        </p>
      )}
      {reading && <Spinner label="Counting the devices…" />}
      {current?.error != null && <InlineError error={current.error} />}
      {counts?.summary !== undefined && (
        <Alert tone={(counts.willRun ?? 0) > 0 ? "info" : "warn"} title={`${plural(counts.selected ?? 0, "device")} in ${counts.label ?? "the selection"}`}>
          {counts.summary}
        </Alert>
      )}
      {counts?.devices && counts.devices.length > 0 && <DeviceList counts={counts} />}
    </div>
  );
}

/** Each device of the selection: the left-out ones first, since they need a look, then those that run it. */
function DeviceList({ counts }: { counts: TargetPreview }) {
  const devices = counts.devices ?? [];
  const left = devices.filter((d) => !d.willRun);
  const run = devices.filter((d) => d.willRun);
  const more = (counts.selected ?? 0) - devices.length;
  return (
    <details className="rounded-md border border-line text-sm">
      <summary className="cursor-pointer px-3 py-2 font-medium">
        Devices one by one ({run.length} will run it, {left.length} left out)
      </summary>
      <ul aria-label="Devices in the selection" className="max-h-56 divide-y divide-line overflow-y-auto border-t border-line">
        {[...left, ...run].map((d) => (
          <li key={d.id} className="flex flex-wrap items-baseline gap-x-2 px-3 py-1.5">
            <span className="font-medium">{d.name}</span>
            <span className="text-xs text-muted">{d.site}</span>
            <span className={`ml-auto text-xs ${d.willRun ? "text-ok" : "text-warn"}`}>{d.willRun ? "Will run it" : `Left out: ${d.why ?? d.reason}`}</span>
          </li>
        ))}
        {more > 0 && <li className="px-3 py-1.5 text-xs text-muted">{plural(more, "more device")} not listed. The counts above include them.</li>}
      </ul>
    </details>
  );
}

/** Asks for the number of devices typed, since a selection can be many. */
export function TypedCount({ willRun, value, onChange, disabled }: { willRun: number; value: string; onChange: (v: string) => void; disabled: boolean }) {
  return <TextField label={`Type ${willRun}, the number of devices, to confirm`} value={value} onChange={(e) => onChange(e.target.value)} inputMode="numeric" autoComplete="off" disabled={disabled || willRun === 0} />;
}
