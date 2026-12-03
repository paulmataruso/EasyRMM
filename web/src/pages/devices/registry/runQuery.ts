import { api, ApiError } from "../../../api/client";
import type { RegistryBulkRun, RegistryChangeItem, RegistryChangeRequest, RegistryChangeRun, RegistryHive, RegistryUndoAllResult, RegistryView, RegistryDataRemoved, RegistryQuery, RegistryResult, RegistryRevealed, RegistryRun, TargetPreview } from "../../../api/types";

/** How often a read is asked about, and how long one is waited for: the run's own limits are 2 minutes queued and 60 seconds running. */
const EVERY_MS = 600;
const GIVE_UP_MS = 190_000;
/** A change waits for an offline device longer (15 minutes), and the person is told when it is still waiting. */
const CHANGE_GIVE_UP_MS = 16 * 60_000;

export interface Started {
  run: RegistryRun;
  result: Promise<RegistryResult>;
}

/** Follows one run until its result can be read. A run that is still open answers 409 run_open, which is waited out. */
export async function follow(runId: string, signal?: AbortSignal, giveUpMs = GIVE_UP_MS): Promise<RegistryResult> {
  const started = Date.now();
  for (;;) {
    if (signal?.aborted) throw new DOMException("aborted", "AbortError");
    try {
      return await api.get<RegistryResult>(`/job-runs/${runId}/result`, undefined, signal);
    } catch (e) {
      if (!(e instanceof ApiError) || e.code !== "run_open") throw e;
    }
    if (Date.now() - started > giveUpMs) throw new Error("The device did not answer in time.");
    await new Promise((r) => setTimeout(r, EVERY_MS));
  }
}

/**
 * Starts one read of a device's registry and follows it: the answer is the run to follow and a promise of its result.
 * A read that is still open answers 409 run_open, which is waited out; anything else a person must see is thrown.
 */
export async function startQuery(deviceId: string, query: RegistryQuery, signal?: AbortSignal): Promise<Started> {
  const run = await api.post<RegistryRun>(`/devices/${deviceId}/registry/query`, query);
  return { run, result: follow(run.runId, signal) };
}

/** Starts a change (ADR-0067, Writes) and follows it. A protected key asks for step-up through the API client. */
export async function startChange(deviceId: string, request: RegistryChangeRequest, signal?: AbortSignal): Promise<{ run: RegistryChangeRun; result: Promise<RegistryResult> }> {
  const run = await api.post<RegistryChangeRun>(`/devices/${deviceId}/registry/change`, request);
  return { run, result: follow(run.runId, signal, CHANGE_GIVE_UP_MS) };
}

/** Puts back what a change did, from its backup; `anyway` drops the check that nothing changed since. */
export async function startUndo(runId: string, body: { anyway?: boolean; confirmName?: string }, signal?: AbortSignal): Promise<{ run: RegistryChangeRun; result: Promise<RegistryResult> }> {
  const run = await api.post<RegistryChangeRun>(`/job-runs/${runId}/registry/undo`, body);
  return { run, result: follow(run.runId, signal, CHANGE_GIVE_UP_MS) };
}

/** Shows one masked value kept apart (ADR-0067, Masked values). The session must have stepped up, which the API client asks for; it is recorded as registry.reveal. */
export function revealMasked(ref: string): Promise<RegistryRevealed> {
  return api.post<RegistryRevealed>(`/registry/masked/${ref}/reveal`, {});
}

/** Removes a change's data: its input, its results and its masked values. Not by the person who made the change. */
export function removeChangeData(jobId: string): Promise<RegistryDataRemoved> {
  return api.post<RegistryDataRemoved>(`/jobs/${jobId}/registry/remove-data`, {});
}

/** An organization, a site or a device group, or devices named one by one: what a job is for (ADR-0064, Targets). */
export type JobTarget = { kind: "devices"; devices: { id: string; name: string }[] } | { kind: "organization" | "site" | "group"; id: string; label: string };

/**
 * What a selection resolves to for a registry change, and which devices it leaves out; with a .reg file (base64), what the
 * file does, and a refusal for a file that cannot be imported. Devices named one by one have no selection to count.
 */
export function previewTargets(selection: { kind: string; id: string } | null, file?: string): Promise<TargetPreview> {
  return api.post<TargetPreview>("/job-targets/preview", { ...(selection ? { selection } : {}), purpose: "registry", ...(file ? { file } : {}) });
}

/**
 * One change on many devices. It needs step-up (the API client asks for it) and the number of devices typed; the server
 * refuses when the selection now resolves to another number.
 */
export function startBulkChange(target: JobTarget, req: { hive?: RegistryHive; view: RegistryView; items?: RegistryChangeItem[]; file?: string; confirmCount: number }): Promise<RegistryBulkRun> {
  const who = target.kind === "devices" ? { deviceIds: target.devices.map((d) => d.id) } : { selection: { kind: target.kind, id: target.id } };
  return api.post<RegistryBulkRun>("/registry/bulk-change", { ...who, ...req });
}

/** Undoes a bulk change on every device it can, each from its own backup. Step-up and the number of devices typed. */
export function undoAll(jobId: string, confirmCount: number, anyway: boolean): Promise<RegistryUndoAllResult> {
  return api.post<RegistryUndoAllResult>(`/jobs/${jobId}/registry/undo-all`, { confirmCount, anyway });
}
