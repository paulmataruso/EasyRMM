import { api } from "../../../../../api/client";
import { failureText, runWinmod } from "../../winmod";
import { MODULE } from "./gpoText";
import type { AdmxStatus, Fetched, Manifest } from "./admx";

export interface SyncProgress {
  step: "listing" | "copying";
  done: number;
  total: number;
}

/**
 * Copies the controller's PolicyDefinitions (ADMX files and one language's ADML files) to the server, in pieces, one controller job
 * each. The listing is read first, page by page; then the server says which files it still needs and the next piece to ask for,
 * until it has them all. Only files the server does not already hold (by hash) are fetched, so a refresh after a new template was
 * added costs a few pieces. The controller's files are only read.
 */
export async function syncTemplates(deviceId: string, lang: string, onProgress: (p: SyncProgress) => void, signal: AbortSignal): Promise<AdmxStatus> {
  const stop = () => {
    if (signal.aborted) throw new DOMException("Stopped.", "AbortError");
  };
  let offset = 0;
  for (let page = 0; page < 20; page++) {
    stop();
    const out = await runWinmod<Manifest>(deviceId, `${MODULE}.admx_manifest`, { lang, offset, pageSize: 150 });
    if (out.failure) throw new Error(failureText(out.failure));
    if (out.lost || !out.data) throw new Error(out.lost ?? "The computer did not answer.");
    onProgress({ step: "listing", done: out.data.offset + out.data.files.length, total: out.data.total });
    if (!out.data.langFound) throw new Error(`The controller has no templates in the language ${lang}. It has: ${out.data.languages.join(", ") || "none"}.`);
    if (out.data.next === null) break;
    offset = out.data.next;
  }
  let lastKey = "";
  let still = 0;
  for (let round = 0; round < 800; round++) {
    stop();
    const st = await api.get<AdmxStatus>(`/devices/${deviceId}/gpo/admx/status`);
    onProgress({ step: "copying", done: st.stored, total: st.listed });
    if (st.ready) return st;
    if (st.listNext !== null) throw new Error("The controller's file list is incomplete. Try again.");
    if (!st.next) throw new Error("The templates could not be copied completely. Try again.");
    const key = `${st.stored}:${st.next.offset}`;
    still = key === lastKey ? still + 1 : 0;
    lastKey = key;
    if (still >= 3) throw new Error("The copy is not moving. A file may have changed on the controller; try again.");
    const out = await runWinmod<Fetched>(deviceId, `${MODULE}.admx_fetch`, { paths: st.next.paths, offset: st.next.offset });
    if (out.failure) throw new Error(failureText(out.failure));
    if (out.lost) throw new Error(out.lost);
  }
  throw new Error("The copy took too many steps. Try again.");
}
