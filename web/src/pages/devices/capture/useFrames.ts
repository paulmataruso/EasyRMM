import { useCallback, useRef, useState } from "react";
import { api } from "../../../api/client";
import type { PacketRow } from "./captureText";

/** One sharkd request, relayed by the server. Only the viewer's requests are allowed there. */
export async function rpc<T>(id: string, method: string, params?: Record<string, unknown>): Promise<T> {
  const r = await api.post<{ result: T }>(`/captures/${id}/rpc`, { method, params });
  return r.result;
}

/** How many rows one request brings. */
export const CHUNK = 200;

interface Rows {
  key: string;
  cache: Map<number, PacketRow>;
  asked: Set<number>;
  pending: number;
  /** The number of rows, once known: the capture's, or where a filtered list ended. */
  end: number | null;
  error: unknown;
}

/**
 * The packet list's rows, loaded in chunks as the list scrolls to them. sharkd applies the display filter before it
 * skips, so any chunk can be asked for at once; a filtered list does not know its length until a chunk comes back short,
 * and says one chunk more than it has until then, so that the scroll goes on. A new filter or capture starts empty, in
 * the render that sees it, so that the rows the list asks for next belong to it.
 */
export function useFrames(id: string, filter: string, frames: number) {
  const key = `${id}\n${filter}\n${frames}`;
  const state = useRef<Rows | null>(null);
  if (state.current === null || state.current.key !== key) {
    state.current = { key, cache: new Map(), asked: new Set(), pending: 0, end: filter ? null : frames, error: null };
  }
  const rows = state.current;
  const [, setVersion] = useState(0);

  const ensure = useCallback(
    (from: number, to: number) => {
      const mine = state.current;
      if (mine === null || mine.key !== key) return;
      for (let c = Math.floor(Math.max(0, from) / CHUNK); c <= Math.floor(Math.max(0, to) / CHUNK); c++) {
        if (mine.asked.has(c)) continue;
        mine.asked.add(c);
        mine.pending += 1;
        setVersion((v) => v + 1);
        void rpc<PacketRow[]>(id, "frames", { filter: filter || undefined, skip: c * CHUNK, limit: CHUNK })
          .then((got) => {
            got.forEach((r, i) => mine.cache.set(c * CHUNK + i, r));
            if (got.length < CHUNK) mine.end = c * CHUNK + got.length;
          })
          .catch((e: unknown) => {
            mine.asked.delete(c);
            mine.error = e;
          })
          .finally(() => {
            mine.pending -= 1;
            setVersion((v) => v + 1);
          });
      }
    },
    [id, filter, key],
  );

  let loaded = 0;
  rows.cache.forEach((_, k) => {
    if (k + 1 > loaded) loaded = k + 1;
  });
  const total = rows.end ?? loaded + CHUNK;
  return { row: (i: number) => rows.cache.get(i), total, known: rows.end !== null, ensure, error: rows.error, loading: rows.pending > 0 };
}
