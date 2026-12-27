import { api } from "../../../../../api/client";
import type { Device } from "../../../../../api/types";
import { confirmText, readModule, runWinmod } from "../../winmod";
import { refusalText } from "../refusals";
import type { HvOperation } from "../tasks/operations";
import type { Guardian } from "./types";

// The guardian copy (ADR-0115 section 8.5, W3-6b): the fallback to the per-VM grant, for a VM that cannot be turned off and for the nodes of a
// cluster. Three requests, each checked, audited and confirmed by the server on its own: the other host makes a one-time key and waits, this
// host sends its guardian encrypted to that key, and the other host adds it. The private keys travel only inside that envelope; the console
// never sees it, nor any key.

export const GUARDIAN_RECEIVE = "hyperv.guardian_receive";
export const GUARDIAN_SEND = "hyperv.guardian_send";
export const GUARDIAN_IMPORT = "hyperv.guardian_import";
export const GUARDIAN_REMOVE = "hyperv.guardian_remove";
export const PAIR_END = "hyperv.op_pair_end";

/** How often the other host's journal is looked at while its key is made, and for how long. */
export const COPY_POLL_MS = 3_000;
export const COPY_WAIT_MS = 3 * 60_000;

export type CopyStage = "receive" | "key" | "send" | "import";

export const COPY_STAGE_TEXT: Record<CopyStage, string> = {
  receive: "Asking the other host to receive the guardian.",
  key: "The other host makes its one-time key.",
  send: "This host sends its guardian, encrypted to that key.",
  import: "The other host adds the guardian and deletes its one-time key.",
};

interface Started {
  opId: string;
  epoch: number;
  state: string;
}

const sleep = (ms: number) => new Promise((resolve) => window.setTimeout(resolve, ms));

/** The step names of the receive (steps.psm1): the key, the wait for the envelope, the key's removal. */
const waits = (op: HvOperation) => {
  const step = (name: string) => (op.steps ?? []).find((s) => s.name === name)?.state;
  return op.state === "running" && step("key") === "done" && step("await") === "running";
};

/**
 * Waits for the receive to wait for its envelope, with its one-time key made. The host's journal is asked to be read each time, so that the
 * server's check of the send sees it within its two minutes.
 */
async function waitForKey(dest: Device, opId: string, pollMs: number): Promise<void> {
  const until = Date.now() + COPY_WAIT_MS;
  while (Date.now() < until) {
    await readModule(dest.id, "hyperv.op_status", {}, { maxAgeSeconds: 5 }).catch(() => undefined);
    const list = await api.get<{ items: HvOperation[] }>(`/devices/${dest.id}/hyperv/operations`);
    const op = list.items.find((o) => o.id === opId);
    if (op && waits(op)) return;
    if (op && !op.open) throw new Error(`${dest.name} ended the receive before it waited. ${op.safeState?.text ?? ""}`.trim());
    await sleep(pollMs);
  }
  throw new Error(`${dest.name} has not made its one-time key yet.`);
}

async function run<T>(deviceId: string, action: string, params: Record<string, unknown>, confirm?: string): Promise<T> {
  const out = await runWinmod<T>(deviceId, action, params, confirm);
  if (out.failure) throw new Error(refusalText(out.failure));
  if (out.lost || out.data === null) throw new Error(out.lost ?? "The host gave no answer.");
  return out.data;
}

/**
 * Copies a guardian of `source` to `dest`. Any failure after the receive started ends it on `dest` (op_pair_end): that deletes its one-time key
 * and changes nothing else, and is refused when the guardian was added already, so nothing is ended that finished.
 */
export async function copyGuardian(source: Device, dest: Device, g: Guardian, onStage: (s: CopyStage) => void, pollMs = COPY_POLL_MS): Promise<void> {
  const opId = crypto.randomUUID();
  const thumbs = { signingThumbprint: g.signingThumbprint.toUpperCase(), encryptionThumbprint: g.encryptionThumbprint.toUpperCase() };
  onStage("receive");
  const started = await run<Started>(
    dest.id,
    GUARDIAN_RECEIVE,
    { opId, pairOpId: crypto.randomUUID(), peerDeviceId: source.id, sourceName: source.name, ...thumbs },
    confirmText(GUARDIAN_RECEIVE, source.name),
  );
  const epoch = started.epoch;
  try {
    onStage("key");
    await waitForKey(dest, opId, pollMs);
    onStage("send");
    await run(source.id, GUARDIAN_SEND, { device: source.name, pairOpId: opId, peerDeviceId: dest.id, ...thumbs }, confirmText(GUARDIAN_SEND, source.name));
    onStage("import");
    await run(dest.id, GUARDIAN_IMPORT, { opId, epoch, sourceName: source.name }, confirmText(GUARDIAN_IMPORT, source.name));
  } catch (e) {
    const why = e instanceof Error ? e.message : String(e);
    const ended = await runWinmod(dest.id, PAIR_END, { opId, epoch }).catch(() => null);
    if (ended && !ended.failure && !ended.lost) throw new Error(`${why} The copy was canceled: ${dest.name} deleted its one-time key, and nothing was added.`);
    throw new Error(`${why} Look at the receive in the Tasks of ${dest.name}, and cancel it there if it still waits.`);
  }
}
