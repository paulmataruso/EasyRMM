import { useCallback, useEffect, useState } from "react";
import { Download, Trash2 } from "lucide-react";
import { api, download, errorMessage, saveDownload } from "../../../api/client";
import type { EventlogArchive, EventlogEvent, EventlogFile, EventlogPreset, EventlogRequest, EventlogResult, EventlogSavedSearch, EventlogSummary } from "../../../api/types";
import { Alert, Badge, Button, Card, Input, Select, Spinner, TableWrap } from "../../../components/ui";
import { endText, levelName, levelTone, sizeText, STATE_TEXT } from "./eventlogText";
import { startOp } from "./runOp";

/** The filters shown, as a saved search keeps them: everything but the text, which is typed again. */
export interface FilterShown {
  channels: string[];
  levels: number[];
  ids: { from: number; to?: number }[];
  excludeIds: { from: number; to?: number }[];
  providers: string[];
  time?: EventlogRequest["time"];
  hasText: boolean;
}

/** Presets and a person's own saved searches (ADR-0068, Presets, counts and saved searches). */
export function PresetsAndSaved({ current, onPreset, onSaved, holdsSensitive }: {
  current: () => FilterShown;
  onPreset: (p: EventlogPreset) => void;
  onSaved: (s: EventlogSavedSearch) => void;
  holdsSensitive: boolean;
}) {
  const [presets, setPresets] = useState<EventlogPreset[]>([]);
  const [saved, setSaved] = useState<EventlogSavedSearch[]>([]);
  const [chosen, setChosen] = useState("");
  const [naming, setNaming] = useState(false);
  const [name, setName] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const loadSaved = useCallback(async () => {
    try {
      setSaved((await api.get<{ items: EventlogSavedSearch[] }>("/eventlog/saved-searches")).items);
    } catch {
      setSaved([]);
    }
  }, []);
  useEffect(() => {
    api
      .get<{ items: EventlogPreset[] }>("/eventlog/presets")
      .then((r) => setPresets(r.items))
      .catch(() => setPresets([]));
    void loadSaved();
  }, [loadSaved]);

  const save = async () => {
    setBusy(true);
    setError(null);
    try {
      const f = current();
      const filter: EventlogSavedSearch["filter"] = { channels: f.channels };
      if (f.levels.length) filter.levels = f.levels;
      if (f.ids.length) filter.ids = f.ids;
      if (f.excludeIds.length) filter.excludeIds = f.excludeIds;
      if (f.providers.length) filter.providers = f.providers;
      if (f.time) filter.time = f.time;
      await api.post("/eventlog/saved-searches", { name, filter, hasText: f.hasText });
      setNaming(false);
      setName("");
      await loadSaved();
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const remove = async (s: EventlogSavedSearch) => {
    setError(null);
    try {
      await api.del(`/eventlog/saved-searches/${s.id}`);
      setChosen("");
      await loadSaved();
    } catch (e) {
      setError(errorMessage(e));
    }
  };

  const chosenSaved = chosen.startsWith("s:") ? saved.find((s) => s.id === chosen.slice(2)) : undefined;
  const pick = (value: string) => {
    setChosen(value);
    if (value.startsWith("p:")) {
      const p = presets.find((x) => x.key === value.slice(2));
      if (p) onPreset(p);
    } else if (value.startsWith("s:")) {
      const s = saved.find((x) => x.id === value.slice(2));
      if (s) onSaved(s);
    }
  };

  return (
    <div className="flex flex-col gap-2" role="group" aria-label="Presets and saved searches">
      <div className="flex flex-wrap items-center gap-2">
        <Select aria-label="Preset or saved search" value={chosen} onChange={(e) => pick(e.target.value)} className="w-auto max-w-72">
          <option value="">Presets and saved searches…</option>
          <optgroup label="Presets">
            {presets.map((p) => (
              <option key={p.key} value={`p:${p.key}`} disabled={p.sensitive && !holdsSensitive}>
                {p.name}
                {p.sensitive && !holdsSensitive ? " (needs permission to see the Security log)" : ""}
              </option>
            ))}
          </optgroup>
          {saved.length > 0 && (
            <optgroup label="Your saved searches">
              {saved.map((s) => (
                <option key={s.id} value={`s:${s.id}`}>
                  {s.name}
                </option>
              ))}
            </optgroup>
          )}
        </Select>
        {chosenSaved && (
          <Button size="sm" variant="ghost" onClick={() => void remove(chosenSaved)} icon={<Trash2 className="size-4" aria-hidden />} aria-label={`Delete the saved search ${chosenSaved.name}`}>
            Delete
          </Button>
        )}
        {!naming ? (
          <Button size="sm" onClick={() => setNaming(true)}>
            Save this search
          </Button>
        ) : (
          <form
            className="flex flex-wrap items-center gap-2"
            onSubmit={(e) => {
              e.preventDefault();
              if (name.trim()) void save();
            }}
          >
            <Input aria-label="Name of the saved search" className="w-56" placeholder="Name" maxLength={100} value={name} onChange={(e) => setName(e.target.value)} autoFocus />
            <Button size="sm" type="submit" variant="primary" disabled={!name.trim() || busy} loading={busy}>
              Save
            </Button>
            <Button size="sm" variant="ghost" onClick={() => setNaming(false)}>
              Cancel
            </Button>
          </form>
        )}
      </div>
      {chosenSaved?.hasText && <p className="text-xs text-muted">This search had text. Text is not saved: type it again.</p>}
      {naming && <p className="text-xs text-muted">The filters are saved; the text of a search is not, since it often holds names or passwords. You type it again each time.</p>}
      {presets.find((p) => chosen === `p:${p.key}`)?.description && <p className="text-xs text-muted">{presets.find((p) => chosen === `p:${p.key}`)?.description}</p>}
      {error && <Alert tone="danger">{error}</Alert>}
    </div>
  );
}

/** A count of what the filter selects: per provider, ID and level, and over time (ADR-0068, Counts). */
export function Counts({ deviceId, request, onFilter, offline }: {
  deviceId: string;
  /** The filters shown as a request for a count: no text; the range is the one counted. */
  request: () => EventlogRequest;
  onFilter: (g: { provider: string; id: number; level: number }) => void;
  offline: boolean;
}) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [result, setResult] = useState<EventlogResult | null>(null);
  const [trend, setTrend] = useState<{ label: string; summary: EventlogSummary } | null>(null);
  const [trendBusy, setTrendBusy] = useState<string | null>(null);

  /**
   * The trend of one event ID in logs that are not collected: the same filters, narrowed to that provider and ID, over
   * 30 days, by the day. It reaches back as far as the computer's own log does (ADR-0068, Counts).
   */
  const showTrend = async (g: { provider: string; id: number; level: number }) => {
    const key = `${g.provider}/${g.id}/${g.level}`;
    setTrendBusy(key);
    setError(null);
    try {
      const req = { ...request(), providers: [g.provider], ids: [{ from: g.id }], excludeIds: [], levels: [g.level], time: { last: "30d" as const } };
      const { result: r } = await startOp(deviceId, req);
      const done = await r;
      if (done.state !== "reported" || !done.summary) throw new Error(done.reason || STATE_TEXT[done.state]);
      setTrend({ label: `${g.provider} ${g.id}`, summary: done.summary });
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setTrendBusy(null);
    }
  };

  const count = async () => {
    setBusy(true);
    setError(null);
    try {
      const { result: r } = await startOp(deviceId, request());
      const done = await r;
      if (done.state !== "reported" || !done.summary) throw new Error(done.reason || STATE_TEXT[done.state]);
      setResult(done);
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  const s: EventlogSummary | undefined = result?.summary;
  const peak = Math.max(1, ...(s?.buckets.map((b) => b.count) ?? [1]));
  return (
    <Card
      title="Counts"
      actions={
        <Button size="sm" onClick={() => void count()} disabled={offline || busy} loading={busy}>
          Count these events
        </Button>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        {!s && !error && !busy && <p className="text-muted">Counts the events the filters select, by provider and ID and over time, without reading their messages. Text is not part of a count.</p>}
        {error && <Alert tone="danger">{error}</Alert>}
        {s && (
          <>
            <p>
              <strong>{s.total.toLocaleString()}</strong> events, by the {s.bucket}. {endText(result?.end, "local") ?? ""}
            </p>
            <div className="flex h-16 items-end gap-px" role="img" aria-label={`Events by the ${s.bucket}`}>
              {s.buckets.map((b) => (
                <span key={b.start} className="min-w-px flex-1 bg-accent/60" style={{ height: `${(b.count / peak) * 100}%` }} title={`${new Date(b.start).toLocaleString()}: ${b.count.toLocaleString()}`} />
              ))}
            </div>
            <TableWrap>
              <table className="w-full text-left text-xs" aria-label="Counts by provider and event ID">
                <thead className="bg-raised text-muted">
                  <tr>
                    <th className="px-2 py-1.5 font-medium">Provider</th>
                    <th className="px-2 py-1.5 font-medium">Event ID</th>
                    <th className="px-2 py-1.5 font-medium">Level</th>
                    <th className="px-2 py-1.5 text-right font-medium">Events</th>
                    <th className="px-2 py-1.5 font-medium">
                      <span className="sr-only">Trend</span>
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {s.groups.map((g) => (
                    <tr key={`${g.provider}/${g.id}/${g.level}`} className="border-t border-line">
                      <td className="px-2 py-1.5">{g.provider}</td>
                      <td className="px-2 py-1.5">
                        <button type="button" className="underline-offset-2 hover:underline" aria-label={`Show the events of ${g.provider} ${g.id}`} onClick={() => onFilter(g)}>
                          {g.id}
                        </button>
                      </td>
                      <td className="px-2 py-1.5">
                        <Badge tone={levelTone(g.level)}>{levelName({ level: g.level })}</Badge>
                      </td>
                      <td className="px-2 py-1.5 text-right">{g.count.toLocaleString()}</td>
                      <td className="px-2 py-1.5">
                        <Button size="sm" variant="ghost" aria-label={`Show the trend of ${g.provider} ${g.id}`} loading={trendBusy === `${g.provider}/${g.id}/${g.level}`} disabled={offline || trendBusy !== null} onClick={() => void showTrend(g)}>
                          Trend
                        </Button>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
            {(s.omitted ?? 0) > 0 && <p className="text-xs text-muted">{s.omitted} smaller groups are not shown.</p>}
            {trend && (
              <div className="flex flex-col gap-1" aria-label={`Trend of ${trend.label}`}>
                <p className="text-xs text-muted">
                  <strong className="text-fg">{trend.label}</strong>: {trend.summary.total.toLocaleString()} events in the last 30 days, by the {trend.summary.bucket}. Only what the computer&apos;s log still holds is counted.
                </p>
                <div className="flex h-12 items-end gap-px" role="img" aria-label={`Events of ${trend.label} by the ${trend.summary.bucket}`}>
                  {trend.summary.buckets.map((b) => (
                    <span key={b.start} className="min-w-px flex-1 bg-accent/60" style={{ height: `${(b.count / Math.max(1, ...trend.summary.buckets.map((x) => x.count))) * 100}%` }} title={`${new Date(b.start).toLocaleString()}: ${b.count.toLocaleString()}`} />
                  ))}
                </div>
              </div>
            )}
          </>
        )}
      </div>
    </Card>
  );
}

/** The archived logs on the computer (ADR-0068, Archived logs): a list to choose from, searched like any other log. */
export function Archives({ deviceId, picked, onToggle, offline }: {
  deviceId: string;
  picked: string[];
  onToggle: (name: string) => void;
  offline: boolean;
}) {
  const [list, setList] = useState<EventlogArchive[] | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const load = async () => {
    setBusy(true);
    setError(null);
    try {
      const { result } = await startOp(deviceId, { op: "archives" });
      const r = await result;
      if (r.state !== "reported") throw new Error(r.reason || STATE_TEXT[r.state]);
      setList(r.archives ?? []);
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  };
  return (
    <div className="flex flex-col gap-1 border-t border-line pt-2 text-xs" role="group" aria-label="Archived logs">
      {list === null ? (
        <Button size="sm" onClick={() => void load()} disabled={offline || busy} loading={busy}>
          Show archived logs
        </Button>
      ) : list.length === 0 ? (
        <p className="text-muted">This computer keeps no archived logs.</p>
      ) : (
        <ul>
          {list.map((a) => (
            <li key={a.name}>
              <label className="flex items-start gap-2 py-0.5" title={a.name}>
                <input type="checkbox" checked={picked.includes(a.name)} onChange={() => onToggle(a.name)} aria-label={a.name} />
                <span className="min-w-0 break-words">
                  {a.channel} <span className="text-muted">archived {new Date(a.modified).toLocaleDateString()}, {sizeText(a.size)}</span>
                </span>
              </label>
            </li>
          ))}
        </ul>
      )}
      {error && <p className="text-danger">{error}</p>}
    </div>
  );
}

const FILE_TEXT: Record<string, string> = {
  uploading: "Arriving from the computer…",
  staged: "Arrived.",
  checking: "Being checked by the server…",
  ready: "Ready to download.",
  refused: "Refused.",
};

/** Saves a file the server holds, asking for the second factor where it needs one. */
export async function saveFile(file: Pick<EventlogFile, "id">, format?: string): Promise<void> {
  saveDownload(await download(`/eventlog-files/${file.id}/download`, format ? { format } : undefined));
}

/**
 * Export (ADR-0068, Export): the events shown as CSV or JSON lines, built from the result the person holds; or a file of
 * the whole filter, made on the computer: JSON lines of up to 100,000 events, or an .evtx with its messages, which cannot
 * be masked and so needs permission to see sensitive data and a second factor.
 */
export function ExportBar({ deviceId, runId, shown, selected, request, holdsSensitive, offline }: {
  deviceId: string;
  /** The run whose result is on screen, and the events it shows. */
  runId: string | null;
  shown: EventlogEvent[];
  selected: EventlogEvent | null;
  /** The filters as a request for a file, to which the format is added. */
  request: () => EventlogRequest;
  holdsSensitive: boolean;
  offline: boolean;
}) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [file, setFile] = useState<{ runId: string; file: EventlogFile } | null>(null);
  const [format, setFormat] = useState<"jsonl" | "evtx">("jsonl");

  const exportShown = async (fmt: "csv" | "jsonl", only?: EventlogEvent) => {
    if (!runId) return;
    setError(null);
    try {
      const params: Record<string, string> = { format: fmt };
      if (only) params.records = `${only.log}:${only.record}`;
      saveDownload(await download(`/job-runs/${runId}/eventlog/export`, params));
    } catch (e) {
      setError(errorMessage(e));
    }
  };

  const makeFile = async () => {
    setBusy(true);
    setError(null);
    setFile(null);
    try {
      const req: EventlogRequest = { ...request(), op: "file", format };
      if (format === "evtx") {
        req.sensitive = true;
        delete req.text; // Windows exports by its own query, which has no text filter
      }
      const started = await startOp(deviceId, req);
      const r = await started.result;
      if (r.state !== "reported") throw new Error(r.reason || STATE_TEXT[r.state]);
      let f = r.files?.[0];
      if (!f) throw new Error(r.errors?.[0]?.message ?? "The computer did not make a file.");
      // A file of lines is checked by the server after it arrives: follow it until it is ready or refused.
      for (let i = 0; f.status === "checking" || f.status === "uploading" || f.status === "staged"; i++) {
        if (i > 300) throw new Error("The file is taking too long to check.");
        await new Promise((res) => setTimeout(res, 2000));
        const again = await api.get<EventlogResult>(`/job-runs/${started.run.runId}/eventlog`);
        f = again.files?.[0] ?? f;
      }
      setFile({ runId: started.run.runId, file: f });
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="flex flex-col gap-2 border-t border-line p-3 text-sm" role="group" aria-label="Export">
      <div className="flex flex-wrap items-center gap-2">
        <span className="text-xs font-medium">Export</span>
        <Button size="sm" onClick={() => void exportShown("csv")} disabled={!runId || shown.length === 0} icon={<Download className="size-4" aria-hidden />}>
          Shown events, CSV
        </Button>
        <Button size="sm" onClick={() => void exportShown("jsonl")} disabled={!runId || shown.length === 0}>
          Shown events, JSON lines
        </Button>
        {selected && (
          <Button size="sm" onClick={() => void exportShown("csv", selected)}>
            This event, CSV
          </Button>
        )}
      </div>
      <div className="flex flex-wrap items-center gap-2">
        <span className="text-xs font-medium">Whole filter, as a file</span>
        <Select aria-label="File format" value={format} onChange={(e) => setFormat(e.target.value as "jsonl" | "evtx")} className="w-auto">
          <option value="jsonl">JSON lines, up to 100,000 events</option>
          <option value="evtx" disabled={!holdsSensitive}>
            .evtx with its messages{holdsSensitive ? "" : " (needs permission to see sensitive data)"}
          </option>
        </Select>
        <Button size="sm" onClick={() => void makeFile()} disabled={offline || busy} loading={busy}>
          Make the file
        </Button>
      </div>
      {format === "evtx" && <p className="text-xs text-muted">An .evtx cannot hide command lines and scripts, so it needs a second factor, and it leaves out the text of the search. It is kept for 24 hours.</p>}
      {busy && <Spinner label="The computer is making the file; this can take a few minutes" />}
      {file && (
        <div className="flex flex-wrap items-center gap-2" aria-label="File made">
          <Badge tone={file.file.status === "ready" ? "ok" : "danger"}>{FILE_TEXT[file.file.status]}</Badge>
          <span className="text-xs text-muted">
            {file.file.name}, {sizeText(file.file.size)}
            {file.file.events ? `, ${file.file.events.toLocaleString()} events` : ""}. Kept until {new Date(file.file.expiresAt).toLocaleString()}.
          </span>
          {file.file.status === "ready" && file.file.kind === "jsonl" && (
            <>
              <Button size="sm" variant="primary" onClick={() => void saveFile(file.file, "jsonl").catch((e: unknown) => setError(errorMessage(e)))}>
                Download JSON lines
              </Button>
              <Button size="sm" onClick={() => void saveFile(file.file, "csv").catch((e: unknown) => setError(errorMessage(e)))}>
                Download CSV
              </Button>
            </>
          )}
          {file.file.status === "ready" && file.file.kind === "evtx" && (
            <Button size="sm" variant="primary" onClick={() => void saveFile(file.file).catch((e: unknown) => setError(errorMessage(e)))}>
              Download .evtx (zip)
            </Button>
          )}
          {file.file.status === "refused" && <span className="text-xs text-danger">{file.file.reason}</span>}
        </div>
      )}
      {error && <Alert tone="danger">{error}</Alert>}
    </div>
  );
}
