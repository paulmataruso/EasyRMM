import { useCallback, useEffect, useRef, useState } from "react";
import { useFirstPage } from "../useFirstPage";
import { useWinmod } from "../useWinmod";

/**
 * A report: read by itself when chosen (the stored result shows at once), and read again by hand after a change or for
 * a further page, as the other directory cards do.
 */
export function useReport<T extends { items: unknown[]; next?: string | null }>(deviceId: string, action: string, params: Record<string, unknown>) {
  const run = useWinmod(deviceId);
  const first = useFirstPage<T>(deviceId, action, params);
  // What the person asked for replaces what was read by itself.
  const asked = useRef(false);
  const [result, setResult] = useState<T | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const key = JSON.stringify(params);
  const load = useCallback(
    async (after?: string) => {
      asked.current = true;
      setBusy(true);
      setError(null);
      setProblem(null);
      try {
        const r = await run<T>(action, { ...(JSON.parse(key) as Record<string, unknown>), ...(after ? { after } : {}) });
        if (!r.ok || !r.data) return setProblem(r.failure?.message ?? "The controller did not answer.");
        const page = r.data;
        setResult((old) => (after && old ? { ...page, items: [...old.items, ...page.items] } : page));
      } catch (e) {
        setError(e);
      } finally {
        setBusy(false);
      }
    },
    [run, action, key],
  );
  useEffect(() => {
    if (first.page && !asked.current) setResult(first.page);
  }, [first.page]);
  return {
    result,
    load,
    busy,
    error: error ?? first.error,
    problem: problem ?? (result ? null : first.problem),
    loading: !result && first.loading && !problem,
  };
}
