import { useRef, useState, type ChangeEvent, type FormEvent } from "react";
import { Upload } from "lucide-react";
import { api, ApiError, errorMessage } from "../../../api/client";
import type { Device, RegistryChangeRun, RegistryDiff, RegistryDiffState, RegistryImportPreview, RegistryResult, RegistryView } from "../../../api/types";
import { Dialog } from "../../../components/Dialog";
import { Alert, Badge, Button, InlineError, Spinner, TableWrap, TextField } from "../../../components/ui";
import { outcomeText } from "./registryEdit";
import { typeName, viewName } from "./registryText";
import { follow } from "./runQuery";

const MAX_BYTES = 256 * 1024;

const ACTION_TEXT: Record<string, string> = {
  create_key: "Make key if missing",
  set_value: "Set value",
  delete_value: "Delete value if there",
  delete_key: "Delete key if there",
};

function toBase64(buf: ArrayBuffer): string {
  const bytes = new Uint8Array(buf);
  let bin = "";
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(bin);
}

/** What the preview's comparison with the computer is doing. */
type Diff = { kind: "none" } | { kind: "reading" } | { kind: "ready"; diffs: RegistryDiff[] } | { kind: "failed"; message: string };

const DIFF_TEXT: Record<RegistryDiffState, string> = {
  added: "Added",
  changed: "Changed",
  deleted: "Deleted",
  unchanged: "Unchanged",
  unknown: "Not compared",
  refused: "Refused",
};

const DIFF_TONE: Record<RegistryDiffState, "ok" | "warn" | "danger" | "neutral" | "info"> = {
  added: "ok",
  changed: "warn",
  deleted: "danger",
  unchanged: "neutral",
  unknown: "info",
  refused: "danger",
};

type Phase = { kind: "pick" } | { kind: "previewing" } | { kind: "preview"; preview: RegistryImportPreview } | { kind: "running"; text: string } | { kind: "done"; result: RegistryResult };

/**
 * Imports a .reg file (ADR-0067, Import): the server reads it and says what it would do, without touching the computer;
 * on confirmation every operation is made in order, each backed up first, and the import stops at the first one that is
 * not made. What was made can be undone from the Changes list.
 */
export function ImportDialog({ device, view, onClose }: { device: Device; view: RegistryView; onClose: (changed: boolean) => void }) {
  const [phase, setPhase] = useState<Phase>({ kind: "pick" });
  const [file, setFile] = useState<string>("");
  const [error, setError] = useState<unknown>(null);
  const [typed, setTyped] = useState("");
  const [needName, setNeedName] = useState(false);
  const [nameError, setNameError] = useState<string | null>(null);
  const [diff, setDiff] = useState<Diff>({ kind: "none" });
  const gone = useRef(false);

  async function pick(e: ChangeEvent<HTMLInputElement>) {
    const f = e.target.files?.[0];
    if (!f) return;
    setError(null);
    if (f.size > MAX_BYTES) {
      setError(new Error("The file is larger than 256 KiB. Split it."));
      return;
    }
    const b64 = toBase64(await f.arrayBuffer());
    setFile(b64);
    setDiff({ kind: "none" });
    setPhase({ kind: "previewing" });
    try {
      const preview = await api.post<RegistryImportPreview>(`/devices/${device.id}/registry/import/preview`, { file: b64, view });
      if (gone.current) return;
      setPhase({ kind: "preview", preview });
      // The comparison with the computer is a read of its own: the operations are shown at once, the differences when it answers.
      if (preview.diffRunId) {
        setDiff({ kind: "reading" });
        follow(preview.diffRunId)
          .then((r) => {
            if (gone.current) return;
            if (r.state !== "reported" || !r.diffs) setDiff({ kind: "failed", message: r.reason || "The computer did not answer." });
            else setDiff({ kind: "ready", diffs: r.diffs });
          })
          .catch((e: unknown) => {
            if (!gone.current) setDiff({ kind: "failed", message: errorMessage(e) });
          });
      } else if (preview.diffNote) {
        setDiff({ kind: "failed", message: preview.diffNote });
      }
    } catch (err) {
      if (gone.current) return;
      setError(err);
      setPhase({ kind: "pick" });
    }
  }

  const protectedKeys = phase.kind === "preview" && phase.preview.protected.length > 0;
  const mustType = protectedKeys || needName;
  const nameMatches = typed.trim() !== "" && typed.trim().toLowerCase() === device.name.trim().toLowerCase();

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (phase.kind !== "preview" || (mustType && !nameMatches)) return;
    setError(null);
    setNameError(null);
    setPhase({ kind: "running", text: "Sending the import…" });
    try {
      const run = await api.post<RegistryChangeRun>(`/devices/${device.id}/registry/import`, { file, view, confirmName: mustType ? typed.trim() : undefined });
      setPhase({ kind: "running", text: "Waiting for the computer…" });
      const result = await follow(run.runId, undefined, 16 * 60_000);
      if (!gone.current) setPhase({ kind: "done", result });
    } catch (err) {
      if (gone.current) return;
      if (err instanceof ApiError && err.field("confirmName")) {
        setNeedName(true);
        setNameError(err.field("confirmName"));
      } else setError(err);
      if (phase.kind === "preview") setPhase(phase);
      else setPhase({ kind: "pick" });
    }
  }

  const preview = phase.kind === "preview" ? phase.preview : null;
  const diffs = diff.kind === "ready" ? diff.diffs : null;
  const diffAt = (i: number) => diffs?.find((d) => d.i === i);
  const counts = (s: RegistryDiffState) => diffs?.filter((d) => d.state === s).length ?? 0;
  const owned = diffs?.filter((d) => d.owner === "owner") ?? [];
  const hardened = diffs?.filter((d) => d.hardening) ?? [];
  const protectedDiffs = diffs?.filter((d) => d.protected) ?? [];
  return (
    <Dialog
      open
      onClose={() => {
        gone.current = true;
        onClose(phase.kind === "done");
      }}
      title="Import a .reg file"
      description={`${device.name}, ${viewName(view)}. Every change is backed up first and recorded.`}
      size="lg"
      footer={
        phase.kind === "done" ? (
          <Button variant="primary" onClick={() => onClose(true)}>
            Close
          </Button>
        ) : (
          <>
            <Button onClick={() => onClose(false)} disabled={phase.kind === "running"}>
              Cancel
            </Button>
            <Button type="submit" form="registry-import-form" variant="primary" loading={phase.kind === "running"} disabled={phase.kind !== "preview" || (mustType && !nameMatches)}>
              Import
            </Button>
          </>
        )
      }
    >
      <form id="registry-import-form" className="flex flex-col gap-3" onSubmit={(e) => void submit(e)}>
        {phase.kind === "done" ? (
          <Summary result={phase.result} />
        ) : (
          <>
            <label className="flex w-fit cursor-pointer items-center gap-2 rounded-md border border-line px-3 py-2 text-sm hover:bg-hover">
              <Upload className="size-4" aria-hidden />
              <span>Choose a .reg file</span>
              <input type="file" accept=".reg,text/plain" className="sr-only" aria-label="Choose a .reg file" onChange={(e) => void pick(e)} disabled={phase.kind === "running"} />
            </label>
            <p className="text-xs text-muted">Version 5.00 in UTF-16 or UTF-8, up to 256 KiB and 2,000 operations, for one hive. Links and types the editor does not write are refused.</p>
            {phase.kind === "previewing" && <Spinner label="Reading the file…" />}
            {preview && (
              <>
                <p className="text-sm">
                  {preview.operations.toLocaleString("en-US")} operations: {preview.valuesSet} values set, {preview.valuesDeleted} deleted, {preview.keysDeleted} keys deleted, up to {preview.keysEnsured} keys made if missing.
                </p>
                {diff.kind === "reading" && <Spinner label="Comparing with the computer…" />}
                {diff.kind === "failed" && (
                  <Alert tone="info" title="Not compared with the computer">
                    {diff.message} The operations are listed as the file gives them.
                  </Alert>
                )}
                {diffs && (
                  <p className="text-sm" aria-label="Differences">
                    On {device.name}: {counts("added")} added, {counts("changed")} changed, {counts("deleted")} deleted, {counts("unchanged")} already as the file wants
                    {counts("unknown") + counts("refused") > 0 ? `, ${counts("unknown") + counts("refused")} not compared` : ""}.
                  </p>
                )}
                {owned.length > 0 && (
                  <Alert tone="warn" title="Some values are set by an owner">
                    {owned.length} of the values here {owned.length === 1 ? "is" : "are"} set by an owner{owned[0]?.policy ? ` (the first: ${owned[0].policy})` : ""}, such as Group Policy, which will set {owned.length === 1 ? "it" : "them"} back.
                  </Alert>
                )}
                {hardened.length > 0 && (
                  <Alert tone="warn" title="Windows hardening set some of these">
                    {hardened.length} {hardened.length === 1 ? "value is" : "values are"} in the hardening record ({[...new Set(hardened.map((d) => d.hardening))].join(", ")}). Changing {hardened.length === 1 ? "it leaves" : "them leaves"} hardening’s undo for {hardened.length === 1 ? "that value" : "those values"}.
                  </Alert>
                )}
                {diffs && diffs.some((d) => d.owner === "cannot_tell") && <p className="text-xs text-muted">For some values the owner cannot be told; something else may set them back.</p>}
                {protectedDiffs.length > 0 && protectedDiffs.length !== preview.operations && <p className="text-xs text-muted">{protectedDiffs.length} operations are on protected keys.</p>}
                {preview.protected.length > 0 && (
                  <Alert tone="warn" title="This file touches protected keys">
                    <ul className="list-disc pl-5">
                      {preview.protected.map((w) => (
                        <li key={w}>{w}</li>
                      ))}
                    </ul>
                    You confirm with your second factor and type the computer’s name.
                  </Alert>
                )}
                <TableWrap>
                  <table className="w-full text-left text-xs" aria-label="Import operations">
                    <thead>
                      <tr className="text-muted">
                        <th className="py-1 pr-2">Line</th>
                        <th className="py-1 pr-2">Operation</th>
                        <th className="py-1 pr-2">Key</th>
                        <th className="py-1 pr-2">Value</th>
                        {diffs && <th className="py-1">On the computer</th>}
                      </tr>
                    </thead>
                    <tbody>
                      {preview.rows.map((r, i) => (
                        <tr key={i} className="border-t border-line align-top">
                          <td className="py-0.5 pr-2">{r.line}</td>
                          <td className="py-0.5 pr-2 whitespace-nowrap">{ACTION_TEXT[r.action] ?? r.action}</td>
                          <td className="py-0.5 pr-2 font-mono break-all">{r.path.join("\\")}</td>
                          <td className="py-0.5 pr-2 font-mono break-all">
                            {r.name !== undefined && (r.name === "" ? "(Default)" : r.name)}
                            {r.action === "set_value" ? <Badge tone="neutral" className="ml-1">{typeName(r.type ?? 0)}</Badge> : null}
                          </td>
                          {diffs && (
                            <td className="py-0.5">
                              {(() => {
                                const d = diffAt(i);
                                if (!d) return null;
                                return (
                                  <span className="flex flex-wrap items-center gap-1">
                                    <Badge tone={DIFF_TONE[d.state]} title={d.message}>
                                      {DIFF_TEXT[d.state]}
                                    </Badge>
                                    {d.state === "changed" && d.type !== undefined && <span className="text-muted">now {typeName(d.type)}, {d.size} bytes</span>}
                                    {d.owner === "owner" && <Badge tone="warn" title={d.policy ? `Policy: ${d.policy}` : undefined}>Set by an owner</Badge>}
                                    {d.owner === "cannot_tell" && <Badge tone="info">Owner unknown</Badge>}
                                    {d.hardening && <Badge tone="warn" title={`Hardening: ${d.hardening}`}>Hardening</Badge>}
                                    {d.protected && <Badge tone="warn" title={d.why}>Protected</Badge>}
                                  </span>
                                );
                              })()}
                            </td>
                          )}
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </TableWrap>
                {preview.more > 0 && <p className="text-xs text-muted">And {preview.more.toLocaleString("en-US")} more operations.</p>}
                {mustType && (
                  <TextField label={`Type the computer’s name, ${device.name}, to confirm`} value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" error={nameError} hint="You will be asked for your second factor when you import." />
                )}
                <p className="text-xs text-muted">The import stops at the first operation that is not made and puts back what it already made. Anything that could not be put back can be undone from the Changes list.</p>
              </>
            )}
            <InlineError error={error} fields={["confirmName"]} />
            {error instanceof Error && !(error instanceof ApiError) && <p className="text-sm text-danger">{errorMessage(error)}</p>}
            {phase.kind === "running" && <Spinner label={phase.text} />}
          </>
        )}
      </form>
    </Dialog>
  );
}

/** What an import did, in counts, with the first item that was not made. */
function Summary({ result }: { result: RegistryResult }) {
  const rolled = result.rollbacks?.filter((r) => r.ok).length ?? 0;
  const notRolled = result.rollbacks?.filter((r) => !r.ok) ?? [];
  if (result.state !== "reported" && result.state !== "unknown") return <Alert tone="danger" title="The import was not made">{result.reason}</Alert>;
  const outs = result.outcomes ?? [];
  if (outs.length === 0) return <Alert tone="warn" title="No answer yet">{result.reason || "The agent stopped before it said what happened. Look at the Changes list."}</Alert>;
  const made = outs.filter((o) => o.ok && o.code !== "unchanged").length - rolled;
  const same = outs.filter((o) => o.code === "unchanged").length;
  const skipped = outs.filter((o) => o.code === "skipped").length;
  const failed = outs.find((o) => !o.ok && o.code !== "skipped");
  return (
    <div className="flex flex-col gap-2" aria-label="Import outcome">
      <Alert tone={failed ? "danger" : "ok"} title={failed ? "The import stopped" : "Imported"}>
        {made} made, {same} already as the file wants, {skipped} not tried.
        {failed && <p>Item {failed.i + 1}: {outcomeText(failed)}</p>}
        {rolled > 0 && <p>{rolled} {rolled === 1 ? "item that was" : "items that were"} made before it stopped {rolled === 1 ? "was" : "were"} put back, so the computer is as it was.</p>}
        {notRolled.length > 0 && <p>{notRolled.length} could not be put back: {notRolled[0]?.message}</p>}
      </Alert>
      {failed && (notRolled.length > 0 || rolled === 0) && <p className="text-sm text-muted">What was made is in the Changes list, and each change there can be undone.</p>}
    </div>
  );
}
